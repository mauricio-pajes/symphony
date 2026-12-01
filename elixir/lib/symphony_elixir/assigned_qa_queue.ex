defmodule SymphonyElixir.AssignedQAQueue do
  @moduledoc "Runs a dedicated Linear QA queue on the existing orchestrator poll."

  alias SymphonyElixir.{AssignedQACLI, AssignedQARecording, Config, OperatorAccess}
  alias SymphonyElixir.Linear.AssignedQA, as: Linear
  alias SymphonyElixir.Tracker.Issue

  defstruct [:binding, :job, :working, waiting: %{}]

  @retry_ms 120_000
  @marker "\n\n## Symphony QA\n\n"

  @spec validate(map()) :: :ok | {:error, :invalid_assigned_qa_queue}
  def validate(%{agent: %{assigned_qa: nil}}), do: :ok

  def validate(%{
        agent: %{assigned_qa: settings, internal_pilot: nil, operator: nil},
        tracker: %{kind: "linear"},
        worker: %{ssh_hosts: []},
        server: %{host: "127.0.0.1"}
      }) do
    keys = ~w(team_id label_id in_progress_state_id human_review_state_id)

    if Enum.all?(keys, &OperatorAccess.uuid?(settings[&1])) and
         settings["in_progress_state_id"] != settings["human_review_state_id"] and
         AssignedQARecording.valid_profile?(settings["recorder"]) do
      :ok
    else
      {:error, :invalid_assigned_qa_queue}
    end
  end

  def validate(_config), do: {:error, :invalid_assigned_qa_queue}

  @spec open(map()) :: struct() | nil
  def open(%{agent: %{assigned_qa: nil}}), do: nil
  def open(config), do: %__MODULE__{binding: scope_from(config)}

  @spec poll(struct(), map(), GenServer.server()) :: struct()
  def poll(%__MODULE__{} = queue, config, supervisor) do
    cond do
      queue.binding != scope_from(config) ->
        stop(queue)

      queue.job != nil ->
        queue

      true ->
        parent = self()
        job = Task.Supervisor.async_nolink(supervisor, fn -> run_one(queue, parent) end)
        %{queue | job: job}
    end
  end

  @spec stop(struct()) :: struct()
  def stop(%__MODULE__{job: %Task{} = job} = queue) do
    Task.shutdown(job, :brutal_kill)
    %{queue | job: nil, working: nil}
  end

  def stop(queue), do: queue

  @spec result(struct(), term()) :: struct()
  def result(%__MODULE__{} = queue, {:scanned, ids, disposition}) do
    result(%{queue | waiting: Map.take(queue.waiting, ids)}, disposition)
  end

  def result(%__MODULE__{} = queue, {:ok, issue}) do
    %{queue | job: nil, working: nil, waiting: Map.delete(queue.waiting, issue["id"])}
  end

  def result(%__MODULE__{} = queue, {:blocked, issue, reason}) do
    detail = %{issue: issue, error: message(reason), blocked_at: DateTime.utc_now(), retry_at: now() + @retry_ms}
    %{queue | job: nil, working: nil, waiting: Map.put(queue.waiting, issue["id"], detail)}
  end

  def result(%__MODULE__{working: {issue, _started}} = queue, :interrupted), do: result(queue, {:blocked, issue, :qa_task_interrupted})
  def result(queue, _idle), do: %{queue | job: nil, working: nil}

  @spec active(struct(), map()) :: struct()
  def active(queue, issue), do: %{queue | working: {issue, DateTime.utc_now()}}

  @spec rows(struct()) :: {map(), map()}
  def rows(%__MODULE__{waiting: waiting, working: working}) do
    blocked =
      Map.new(waiting, fn {id, detail} ->
        issue = tracker_issue(detail.issue)
        {id, %{identifier: issue.identifier, issue: issue, error: detail.error, blocked_at: detail.blocked_at}}
      end)

    case working do
      {raw, started} ->
        issue = tracker_issue(raw)

        row = %{
          issue: issue,
          identifier: issue.identifier,
          started_at: started,
          session_id: nil,
          codex_app_server_pid: nil,
          codex_input_tokens: 0,
          codex_output_tokens: 0,
          codex_total_tokens: 0,
          last_codex_timestamp: nil,
          last_codex_message: "Assigned QA",
          last_codex_event: nil
        }

        {%{issue.id => row}, Map.delete(blocked, issue.id)}

      nil ->
        {%{}, blocked}
    end
  end

  defp tracker_issue(issue) do
    %Issue{id: issue["id"], identifier: issue["identifier"], title: issue["title"], state: issue["state"]["name"], url: issue["url"]}
  end

  defp run_one(queue, parent) do
    scope = queue.binding

    with {:ok, issues} <- Linear.candidates(scope),
         true <- scope_from(Config.settings!()) == scope do
      disposition =
        case Enum.find(issues, &due?(queue, &1)) do
          nil -> :idle
          item -> attempt(scope, item, parent)
        end

      {:scanned, Enum.map(issues, & &1["id"]), disposition}
    else
      _unavailable -> :idle
    end
  end

  defp due?(queue, item) do
    case Map.get(queue.waiting, item["id"]) do
      %{retry_at: due} -> now() >= due
      nil -> true
    end
  end

  defp attempt(scope, item, parent) do
    with {:ok, jira} <- jira_link(item["description"]),
         description = active_body(item),
         {:ok, active} <- Linear.project(scope, item, scope.progress, description) do
      send(parent, {:assigned_qa_active, self(), active})
      prepare(scope, active, jira)
    else
      {:error, reason} -> {:blocked, item, reason}
    end
  end

  defp active_body(%{"state" => %{"name" => "In Progress"}, "description" => description}), do: description
  defp active_body(item), do: body(item, "Preparing the independent QA run.")

  defp prepare(scope, item, jira) do
    workspace = Path.join(Config.local_workspace_root(), item["id"])

    with {:ok, plan} <- AssignedQACLI.prepare_issue(workspace, jira),
         true <- scope_from(Config.settings!()) == scope,
         true <- not is_nil(scope.recorder) || {:error, :qa_recording_waiting},
         {:ok, ready} <- project_recording(scope, item, workspace) do
      record(scope, ready, workspace, plan)
    else
      {:error, reason} -> blocked(scope, item, reason)
      false -> {:blocked, item, :qa_configuration_changed}
    end
  end

  defp project_recording(scope, item, workspace) do
    if AssignedQARecording.reserved?(workspace) do
      {:ok, item}
    else
      Linear.project(scope, item, scope.progress, body(item, "Plan ready. Preparing recorded execution."))
    end
  end

  defp record(scope, item, workspace, plan) do
    with {:ok, result} <- AssignedQARecording.execute(scope.recorder, workspace, plan),
         true <- scope_from(Config.settings!()) == scope,
         {:ok, ^plan} <- AssignedQACLI.prepare_issue(workspace, plan["source"]["ticket"]),
         :ok <- Linear.confirm_attachment(scope, item["id"], result.attachment_id, result.video),
         true <- scope_from(Config.settings!()) == scope,
         {:ok, updated} <- Linear.project(scope, item, scope.review, body(item, review_body(result))) do
      {:ok, updated}
    else
      {:error, reason} -> blocked(scope, item, reason)
      _changed -> {:blocked, item, :qa_configuration_changed}
    end
  end

  defp blocked(scope, item, reason) do
    if scope_from(Config.settings!()) == scope do
      case Linear.project(scope, item, scope.progress, body(item, message(reason))) do
        {:ok, updated} -> {:blocked, updated, reason}
        _unconfirmed -> {:blocked, item, reason}
      end
    else
      {:blocked, item, reason}
    end
  end

  defp body(item, text) do
    [source | _] = String.split(item["description"], @marker, parts: 2)
    String.trim_trailing(source) <> @marker <> text
  end

  defp jira_link(description) when is_binary(description) do
    line = description |> String.split("\n", parts: 2) |> hd() |> String.trim()
    link = Regex.replace(~r/^\[(https:\/\/[^\]]+)\]\(<?\1>?\)$/, line, "\\1") |> String.trim_leading("<") |> String.trim_trailing(">")

    case URI.parse(link) do
      %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil, path: "/browse/" <> _key} when is_binary(host) ->
        {:ok, link}

      _invalid ->
        {:error, :qa_source_unbound}
    end
  end

  defp jira_link(_description), do: {:error, :qa_source_unbound}

  defp review_body(result) do
    summary = "Recorded QA awaits your review. #{result.cases} cases, #{result.failures} failed."
    summary <> "\n\n![QA recording (MP4)](#{result.video})"
  end

  defp message({:qa_profiles_unavailable, roles}) do
    unavailable = roles |> Enum.reject(&(&1.reason == :available)) |> Enum.map_join(", ", &Atom.to_string(&1.provider))
    "Blocked. Enrolled profiles are unavailable for #{unavailable}."
  end

  defp message(:qa_recording_waiting), do: "Plan ready. Waiting for an enrolled interactive recording session."
  defp message(:invalid_private_qa_request), do: "Waiting for the private Jira, change and demo snapshot."
  defp message({:qa_recording_preflight, "vpn_unavailable"}), do: "Waiting for the recording host to reach the staging network. Check its VPN."
  defp message({:qa_recording_preflight, "session_missing"}), do: "Waiting for sign-in on the enrolled recording host."
  defp message({:qa_recording_preflight, "credential_missing"}), do: "Waiting for the staging credential in the recording host's approved store."
  defp message({:qa_recording_preflight, "credential_rejected"}), do: "The staging service rejected the credential. Renew access on the recording host."
  defp message({:qa_recording_preflight, "environment_mismatch"}), do: "The recording host's workspace, environment or fixture did not match the QA plan."
  defp message({:qa_recording_preflight, "executor_unavailable"}), do: "Waiting for the enrolled recording host or browser to become available."
  defp message(:qa_recording_preflight_unconfirmed), do: "The recording host's preflight did not return a valid result. Check the private runner configuration."
  defp message(:qa_recording_unconfirmed), do: "Blocked. The last recording attempt needs inspection before any replay."
  defp message(:qa_attachment_unconfirmed), do: "Blocked. Linear did not find the verified QA video attached to this card."
  defp message(:qa_linear_unavailable), do: "Waiting for Linear to respond so Symphony can verify the QA card."
  defp message(:qa_task_interrupted), do: "Blocked. The QA task was interrupted and will reconcile its saved state."
  defp message(_reason), do: "Blocked. Check the private QA run before retrying."

  defp scope_from(%{agent: %{assigned_qa: nil}}), do: nil

  defp scope_from(%{agent: %{assigned_qa: settings}, tracker: tracker, workspace: workspace}) do
    %{
      tracker: tracker,
      workspace: workspace,
      team: settings["team_id"],
      label: settings["label_id"],
      progress: settings["in_progress_state_id"],
      review: settings["human_review_state_id"],
      recorder: settings["recorder"]
    }
  end

  defp now, do: System.monotonic_time(:millisecond)
end
