defmodule SymphonyElixir.InternalPilot do
  @moduledoc """
  Opt-in Linear-to-Human-Review pilots driven by the daemon's poll loop.

  Owns one selected issue under the orchestrator process. The host reads and
  projects Linear state. Containers run enrolled commands with no credentials,
  network, or tracker tools. Fixture effects remain the default; real repository
  work requires an explicitly enrolled project profile.
  """

  require Logger

  alias SymphonyElixir.AgentProfiles.{Availability, Profile}
  alias SymphonyElixir.AgentRouter
  alias SymphonyElixir.AgentRouter.Request
  alias SymphonyElixir.{AgentRouting, EngineeringPolicy, InternalAdmission, InternalDispatch, InternalWorkflow, Tracker}
  alias SymphonyElixir.InternalCheckpoint
  alias SymphonyElixir.InternalContainerWorker, as: Worker
  alias SymphonyElixir.InternalPilotEvidence, as: Evidence
  alias SymphonyElixir.InternalPilotInventory, as: Inventory
  alias SymphonyElixir.InternalPilotProviders, as: Providers
  alias SymphonyElixir.InternalPilotRepository, as: Repository
  alias SymphonyElixir.InternalProject
  alias SymphonyElixir.InternalProjectProgress
  alias SymphonyElixir.InternalPublication
  alias SymphonyElixir.InternalReadiness
  alias SymphonyElixir.InternalReviewMonitor
  alias SymphonyElixir.InternalReviewVideo
  alias SymphonyElixir.Jira.Client, as: Jira
  alias SymphonyElixir.Linear.InternalPilot, as: Linear
  alias SymphonyElixir.{OperatorAccess, OperatorIntake}

  @jira_origin "https://jira.fixture.test"
  @criteria "fixture-response"
  @requirements "Acceptance criteria:\n- The result file contains fixture-response."
  @expected "fixture-response\n"
  @review "Human Review"
  @start_states ["todo", "to do"]
  @demo_modes [:api_demo, :ui_filter, :ui_sort]
  @independent_modes [:multi_agent | @demo_modes]
  @engineering_modes ["engineering_api", "engineering_ui", "engineering_scope"]
  @pilot_options ~w(implementation demo_runner frontend_runner queue_since in_progress_state_id inline_demos publication_runner review_runner readiness_runner ready_for_test_state_id)
  @provider_retry_delays [5_000, 15_000]
  @project_stage_errors [:project_provider_waiting, :project_provider_unavailable, :project_adapter_unavailable]
  @retryable_provider_errors [
    :gemini_pilot_invalid_plan,
    :gemini_pilot_missing_structured_output,
    :gemini_pilot_timeout,
    :codex_pilot_invalid_proposal,
    :codex_pilot_timeout,
    :claude_pilot_invalid_review,
    :claude_pilot_timeout
  ]
  @transition_observation_window_ms 20_000
  @phase_specs %{
    understanding: {:codex, :research, "test ! -e result.txt"},
    investigation: {:codex, :research, "test ! -e result.txt"},
    planning: {:gemini, :research, "test ! -e result.txt"},
    implementation: {:codex, :implement, "printf 'fixture-response\\n' > result.txt"},
    validation: {:codex, :test, "test \"$(cat result.txt)\" = fixture-response"},
    review: {:claude, :review, "test \"$(cat result.txt)\" = fixture-response"},
    demo: {:gemini, :test, "test \"$(cat result.txt)\" = fixture-response"}
  }

  defstruct [
    :config,
    :scope,
    :boot_id,
    :journal,
    :worker,
    :workspace,
    :image,
    :mode,
    :plan,
    :proposal,
    :review,
    :demo_runner,
    :frontend_runner,
    :demo_evidence,
    :effects,
    :item,
    :source,
    :run,
    :prepared,
    :task,
    :started_at,
    :reason,
    :current,
    :queue_since,
    :provider_retry,
    :transition_observation_until,
    :recoverable,
    :engineering,
    :operator_profile,
    provider_retries: %{},
    history: %{}
  ]

  @type t :: %__MODULE__{}

  @doc "Handles owner commands through the journal-owning daemon after a fresh local observation."
  @spec operator(t() | nil, String.t(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def operator(%__MODULE__{mode: :project}, _id, action, _params) when action in ["approve", "qa"],
    do: {:error, :project_stops_at_human_review}

  def operator(%__MODULE__{recoverable: true, scope: %{issue_id: id}, run: %{phase: phase}}, id, "status", _params)
      when phase in [:understanding, :investigation, :planning, :implementation, :validation, :review, :demo],
      do: {:ok, %{phase: phase}}

  def operator(%__MODULE__{recoverable: true, scope: %{issue_id: id}} = pilot, id, action, params) do
    with {:ok, run, observed, _item} <- observe_review_checkpoint(pilot),
         binding when not is_nil(binding) <- InternalWorkflow.review_binding(run) do
      approval_id = approval_id(binding)
      operator_action(action, params, run, binding, approval_id, {pilot.journal, journal_scope(pilot), observed})
    else
      _stale_or_early -> {:error, :review_package_unconfirmed}
    end
  end

  def operator(_pilot, _id, _action, _params), do: {:error, :operator_review_unbound}

  defp operator_action("status", _params, run, _binding, id, _target), do: {:ok, operator_summary(run, id)}

  defp operator_action("approve", %{"package" => id}, %{phase: phase, qa_feedback: nil} = run, _binding, id, _target)
       when phase in [:code_complete, :review_monitoring, :ready_for_test],
       do: {:ok, operator_summary(run, id)}

  defp operator_action("approve", %{"package" => id}, run, binding, id, {journal, scope, observed}) do
    approval = %{actor: run.owner_id, binding: binding, ref: "operator:" <> id}

    with {:ok, next} <- InternalCheckpoint.transition(journal, scope, observed, {:approve, approval, binding}) do
      {:ok, operator_summary(next, id)}
    end
  end

  defp operator_action("qa", %{"package" => id, "text" => text}, run, binding, id, {journal, scope, observed}) do
    feedback = %{actor: run.owner_id, binding: binding, text: text}

    with {:ok, next} <- InternalCheckpoint.transition(journal, scope, observed, {:qa, feedback}) do
      {:ok, operator_summary(next, id)}
    end
  end

  defp operator_action(_action, _params, _run, _binding, _id, _target), do: {:error, :stale_operator_package}

  defp operator_summary(run, id) do
    %{phase: run.phase, package: id, feedback_pending: not is_nil(run.qa_feedback), publication_pending: run.phase == :code_complete, candidate: run.artifact.heads, demo: run.demo_ref}
  end

  defp approval_id(binding) do
    heads = binding.heads |> Enum.sort() |> Enum.map(fn {repo, %{base: base, head: head}} -> [repo, base, head] end)
    fields = binding |> Map.delete(:heads) |> Enum.sort() |> Enum.map(fn {key, value} -> [key, value] end)
    digest(Jason.encode!([fields, heads]))
  end

  @spec validate(map()) :: :ok | {:error, term()}
  def validate(%{agent: %{internal_pilot: %{"implementation" => "project"}}} = config),
    do: InternalProject.validate(config)

  def validate(%{agent: %{internal_pilot: nil}}), do: :ok

  def validate(%{agent: %{internal_pilot: pilot}, tracker: tracker, workspace: workspace, worker: worker} = config) do
    with mode when mode in ["fixture", "recoverable_fixture", "codex", "multi_agent", "api_demo", "queue" | @engineering_modes] <-
           Map.get(pilot, "implementation", "fixture"),
         true <- configured_runners?(mode, Map.fetch(pilot, "demo_runner"), Map.fetch(pilot, "frontend_runner")),
         {:ok, _since} <- queue_since(mode, Map.get(pilot, "queue_since")),
         true <- optional_effects?(mode, pilot),
         settings = Map.drop(pilot, @pilot_options),
         true <- scoped_settings?(mode, settings),
         %{
           "human_review_state_id" => review,
           "state_directory" => directory,
           "docker_socket" => socket,
           "image" => image
         } <- settings,
         true <- uuid?(review) and absolute?(directory) and absolute?(socket),
         true <- progress_state?(mode, Map.get(pilot, "in_progress_state_id"), review),
         true <- is_binary(image) and Regex.match?(~r/\Asha256:[a-f0-9]{64}\z/, image),
         true <- tracker.kind == "linear" and is_binary(tracker.project_slug) and tracker.project_slug != "",
         true <- allowed_endpoint?(tracker.endpoint) and worker.ssh_hosts == [] and absolute?(workspace.root),
         true <- operator_boundary?(config, pilot, mode),
         true <- Enum.any?(tracker.active_states, &start_state?/1),
         true <- @review not in (tracker.active_states ++ tracker.terminal_states) do
      :ok
    else
      _invalid -> {:error, :invalid_internal_pilot_config}
    end
  end

  defp operator_boundary?(config, _pilot, mode) when mode in @engineering_modes do
    is_map(config.agent.operator) and OperatorAccess.validate(config) == :ok
  end

  defp operator_boundary?(config, pilot, _mode),
    do: not OperatorAccess.fixture?(pilot) or config.tracker.endpoint != "https://api.linear.app/graphql"

  @spec open(map()) :: {:ok, t() | nil} | {:error, term()}
  def open(%{agent: %{internal_pilot: nil}}), do: {:ok, nil}

  def open(config) do
    settings = config.agent.internal_pilot
    root = config.workspace.root
    boot = unique_id()

    scope = %{
      issue_id: settings["issue_id"],
      review_id: settings["human_review_state_id"],
      progress_id: settings["in_progress_state_id"],
      ready_id: settings["ready_for_test_state_id"],
      tracker: config.tracker
    }

    with {:ok, worker} <- Worker.open(settings["docker_socket"], root),
         {:ok, journal} <- open_journal(settings["state_directory"], root, boot),
         {:ok, since} <- queue_since(settings["implementation"], settings["queue_since"]) do
      pilot = %__MODULE__{
        config: pinned(config),
        scope: scope,
        boot_id: boot,
        journal: journal,
        worker: worker,
        workspace: if(scope.issue_id, do: Path.join(root, "pilot@" <> scope.issue_id), else: root),
        image: settings["image"],
        mode: pilot_mode(settings["implementation"]),
        recoverable: OperatorAccess.fixture?(settings) or settings["implementation"] == "project",
        engineering: settings["implementation"] in ["project" | @engineering_modes],
        operator_profile: config.agent.operator,
        demo_runner: settings["demo_runner"],
        frontend_runner: settings["frontend_runner"],
        effects: %{
          inline_demos: settings["inline_demos"] == true or settings["implementation"] == "project",
          publisher: settings["publication_runner"],
          attempted: nil,
          monitor: settings["review_runner"],
          readiness: settings["readiness_runner"],
          poll_delay: 5_000,
          poll_after: System.monotonic_time(:millisecond)
        },
        queue_since: since
      }

      {:ok, if(pilot.mode == :queue, do: recover_queue(pilot), else: recover_at_start(pilot))}
    end
  end

  @spec poll(t(), map(), GenServer.server()) :: t()
  def poll(%__MODULE__{mode: :queue} = queue, config, supervisor), do: poll_queue(queue, config, supervisor)

  def poll(%__MODULE__{} = pilot, config, supervisor) do
    cond do
      pilot.reason == :pilot_configuration_changed ->
        pilot

      pinned(config) != pilot.config ->
        stop(pilot, :pilot_configuration_changed)

      pilot.mode == :project and pilot.provider_retry != nil ->
        poll_project_retry(pilot, supervisor)

      pilot.reason in [:human_review, :review_monitoring, :ready_for_test, :review_projection_unconfirmed, :review_observation_unconfirmed] ->
        pilot |> interrupt_publication_for_qa() |> maybe_publish(supervisor) |> maybe_monitor(supervisor)

      true ->
        observe(pilot, supervisor, Linear.read(pilot.scope))
    end
  end

  @spec worker_result(t(), reference(), term(), map()) :: t()
  def worker_result(
        %__MODULE__{mode: :queue, current: %{task: %Task{ref: ref}, run: %{phase: phase}} = current} = queue,
        ref,
        {:provider, phase, {:error, reason}} = result,
        config
      )
      when reason in @retryable_provider_errors do
    attempt = Map.get(queue.provider_retries, phase, 0)

    with delay when is_integer(delay) <- Enum.at(@provider_retry_delays, attempt),
         true <- pinned(config) == queue.config,
         :ok <- verify_provider_retry(current) do
      Process.demonitor(ref, [:flush])
      next_attempt = attempt + 1
      retry = %{attempt: next_attempt, due_at_ms: System.monotonic_time(:millisecond) + delay, error: reason}
      log(current, "retrying provider phase=#{phase} attempt=#{next_attempt} after_ms=#{delay} reason=#{reason}")

      %{queue | current: %{current | task: nil}, provider_retry: retry, provider_retries: Map.put(queue.provider_retries, phase, next_attempt)}
    else
      _unavailable -> finish_queue_run(queue, worker_result(current, ref, result, config))
    end
  end

  def worker_result(%__MODULE__{mode: :queue, current: %__MODULE__{} = current} = queue, ref, result, config) do
    finish_queue_run(queue, worker_result(current, ref, result, config))
  end

  def worker_result(%__MODULE__{mode: :project, task: %Task{ref: ref}} = pilot, ref, {:proposal, phase, result}, config) do
    Process.demonitor(ref, [:flush])
    pilot = %{pilot | task: nil}

    case {phase == pilot.run.phase and pinned(config) == pilot.config, result} do
      {true, {:ok, step}} ->
        %{pilot | proposal: step}

      {true, {:error, reason}} when reason in @project_stage_errors ->
        defer_project_stage(pilot, reason)

      {true, {:error, reason}} when is_atom(reason) ->
        stop(pilot, reason)

      _stale ->
        stop(pilot, :project_phase_unconfirmed)
    end
  end

  def worker_result(%__MODULE__{mode: :scope_fixture, task: %Task{ref: ref}} = pilot, ref, {:scope_assessment, result}, config) do
    Process.demonitor(ref, [:flush])
    accept_scope_assessment(%{pilot | task: nil}, result, config)
  end

  def worker_result(%__MODULE__{task: %Task{ref: ref}} = pilot, ref, {:publication, result}, config) do
    Process.demonitor(ref, [:flush])
    finish_publication(%{pilot | task: nil}, result, config)
  end

  def worker_result(%__MODULE__{task: %Task{ref: ref}} = pilot, ref, {:review_monitor, result}, config) do
    Process.demonitor(ref, [:flush])
    finish_monitor(%{pilot | task: nil}, result, config)
  end

  def worker_result(%__MODULE__{task: %Task{ref: ref}} = pilot, ref, result, config) do
    Process.demonitor(ref, [:flush])
    pilot = %{pilot | task: nil}

    case result do
      {:demo, {:ok, evidence}} when pilot.mode in @demo_modes ->
        accept_demo(pilot, evidence, config)

      {:demo, {:error, reason}} when is_atom(reason) ->
        stop(pilot, reason)

      {:provider, phase, {:ok, response}} when phase == pilot.run.phase and is_nil(pilot.prepared) ->
        accept_provider_response(pilot, phase, response, config)

      {:provider, phase, {:error, reason}} when phase == pilot.run.phase and is_atom(reason) ->
        stop(pilot, reason)

      {:ok, observed} ->
        settle_observed(pilot, observed, config)

      _failure ->
        stop(pilot, :pilot_worker_failed)
    end
  end

  def worker_result(pilot, _ref, _result, _config), do: pilot

  defp defer_project_stage(pilot, reason) do
    phase = pilot.run.phase
    count = Map.get(pilot.provider_retries, phase, 0)
    retries = Map.put(pilot.provider_retries, phase, count + 1)
    log(pilot, "project stage deferred phase=#{phase} reason=#{reason} attempt=#{count + 1}")

    delay = Enum.at(@provider_retry_delays, count)
    delay = if is_nil(delay) and reason != :project_adapter_unavailable, do: 60_000, else: delay

    case delay do
      nil ->
        # No lease was acquired. Preserve the ready checkpoint for a verified
        # restart instead of converting a transient provider error into a tombstone.
        %{pilot | reason: :project_recovery_required, provider_retry: nil, provider_retries: retries}

      delay ->
        retry = %{attempt: count + 1, due_at_ms: System.monotonic_time(:millisecond) + delay, error: reason}
        %{pilot | reason: :project_stage_waiting, provider_retry: retry, provider_retries: retries}
    end
  end

  defp poll_project_retry(pilot, supervisor) do
    if System.monotonic_time(:millisecond) >= pilot.provider_retry.due_at_ms do
      case verify_provider_retry(pilot) do
        :ok -> observe(%{pilot | provider_retry: nil, reason: nil}, supervisor, Linear.read(pilot.scope))
        _unconfirmed -> stop(pilot, :pilot_retry_requires_inspection)
      end
    else
      pilot
    end
  end

  defp accept_scope_assessment(pilot, result, config) do
    with {:ok, assessment} <- result,
         true <- pinned(config) == pilot.config,
         {:ok, item} <- Linear.read(pilot.scope),
         true <- current_source?(pilot, item),
         {:ok, _ref} <- save_evidence(pilot, :scope_assessment, assessment) do
      stop(pilot, :pilot_scope_requires_clarification)
    else
      _unconfirmed -> stop(pilot, :pilot_invalid_scope_assessment)
    end
  end

  defp accept_demo(pilot, evidence, config) do
    cond do
      pinned(config) != pilot.config ->
        stop(pilot, :pilot_configuration_changed)

      pilot.engineering ->
        accept_engineering_demo(pilot, evidence)

      true ->
        advance_review(%{pilot | demo_evidence: evidence})
    end
  end

  defp accept_engineering_demo(pilot, evidence) do
    case demo_description(%{pilot | demo_evidence: evidence}, pilot.run.artifact.revision) do
      {:ok, _description} -> %{pilot | demo_evidence: evidence}
      {:error, _invalid} -> stop(pilot, :pilot_demo_unconfirmed)
    end
  end

  defp accept_provider_response(pilot, phase, response, config) do
    if pinned(config) == pilot.config do
      {key, message} =
        case phase do
          :planning -> {:plan, "received Gemini plan"}
          :implementation -> {:proposal, "received bounded Codex proposal"}
          :review -> {:review, "received Claude Code verdict"}
        end

      log(pilot, message)
      Map.replace!(pilot, key, response)
    else
      stop(pilot, :pilot_configuration_changed)
    end
  end

  @spec worker_down(t(), reference()) :: t()
  def worker_down(%__MODULE__{mode: :queue, current: %__MODULE__{} = current} = queue, ref) do
    finish_queue_run(queue, worker_down(current, ref))
  end

  def worker_down(%__MODULE__{task: %Task{ref: ref}} = pilot, ref) do
    stop(%{pilot | task: nil}, :pilot_worker_exited)
  end

  def worker_down(pilot, _ref), do: pilot

  @spec stop(t(), atom()) :: t()
  def stop(%__MODULE__{mode: :queue, current: current} = queue, reason) do
    queue = if current, do: archive_queue_run(queue, stop(current, reason)), else: queue
    %{queue | reason: reason}
  end

  def stop(%__MODULE__{} = pilot, reason) do
    if pilot.task, do: Task.shutdown(pilot.task, :brutal_kill)

    reason =
      case InternalDispatch.recover(pilot.worker, pilot.journal, journal_scope(pilot)) do
        :ok ->
          reason

        {:error, :no_lease} ->
          hold_inactive(pilot, reason)

        {:error, error} ->
          log(pilot, "lease requires reconciliation: #{inspect(error)}")
          :pilot_lease_unresolved
      end

    %{pilot | task: nil, reason: reason}
  end

  defp recover_at_start(pilot) do
    case InternalAdmission.lookup(pilot.journal, journal_scope(pilot)) do
      {:ok, nil} ->
        pilot

      {:ok, %{status: :ready, lease: nil, checkpoint: _}} when pilot.recoverable ->
        %{pilot | reason: :pilot_restore_pending}

      {:ok, %{status: :review_pending}} ->
        reason = if pilot.engineering, do: :pilot_engineering_review_pending, else: :pilot_review_transition_unconfirmed
        %{pilot | reason: reason}

      {:ok, %{status: :human_review}} when is_binary(pilot.effects.publisher) or is_binary(pilot.effects.monitor) ->
        %{pilot | reason: :human_review}

      {:ok, _previous} ->
        stop(pilot, :pilot_parked_after_restart)

      {:error, _reason} ->
        %{pilot | reason: :pilot_journal_unavailable}
    end
  end

  defp recover_queue(queue) do
    with {:ok, records} <- InternalAdmission.records(queue.journal),
         :ok <- reconcile_queue_leases(queue, Map.to_list(records)) do
      %{queue | reason: nil}
    else
      _failure -> %{queue | reason: :pilot_queue_recovery_blocked}
    end
  end

  defp reconcile_queue_leases(queue, records) do
    project = queue.scope.tracker.project_slug

    Enum.reduce_while(records, :ok, fn
      {{^project, _issue_id}, %{lease: nil}}, :ok ->
        {:cont, :ok}

      {{^project, _issue_id} = scope, _active}, :ok ->
        case InternalDispatch.recover(queue.worker, queue.journal, scope) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end

      _foreign, :ok ->
        {:halt, {:error, :pilot_queue_project_changed}}
    end)
  end

  defp poll_queue(queue, config, supervisor) do
    cond do
      queue.reason == :pilot_configuration_changed -> queue
      pinned(config) != queue.config -> stop(queue, :pilot_configuration_changed)
      queue.reason == :pilot_queue_recovery_blocked -> recover_queue(queue)
      queue.provider_retry != nil -> poll_provider_retry(queue, config, supervisor)
      queue.current != nil -> finish_queue_run(queue, poll(queue.current, config, supervisor))
      true -> admit_next_queue_issue(queue, supervisor)
    end
  end

  defp poll_provider_retry(%{current: current, provider_retry: retry} = queue, config, supervisor) do
    if System.monotonic_time(:millisecond) >= retry.due_at_ms do
      queue = %{queue | provider_retry: nil}

      case verify_provider_retry(current) do
        :ok -> finish_queue_run(queue, poll(current, config, supervisor))
        {:error, _reason} -> finish_queue_run(queue, stop(current, :pilot_retry_requires_inspection))
      end
    else
      queue
    end
  end

  defp verify_provider_retry(%{run: %{run_id: run_id, generation: generation}, boot_id: boot_id} = pilot) do
    with {:ok, %{run_id: ^run_id, generation: ^generation, boot_id: ^boot_id} = record} <-
           InternalAdmission.lookup(pilot.journal, journal_scope(pilot)),
         %{status: :ready, lease: nil, workspace_id: id} <- record,
         {:ok, ^id} <- Worker.workspace_id(pilot.worker, pilot.workspace) do
      :ok
    else
      _mismatch -> {:error, :pilot_retry_scope_changed}
    end
  end

  defp admit_next_queue_issue(queue, supervisor) do
    case InternalAdmission.records(queue.journal) do
      {:ok, records} ->
        recover_inline_review(queue, records) || admit_queue_candidate(queue, records, supervisor)

      {:error, _reason} ->
        queue
    end
  end

  defp admit_queue_candidate(queue, records, supervisor) do
    states = Enum.filter(queue.scope.tracker.active_states, &start_state?/1)

    case Tracker.fetch_issues_by_states(states) do
      {:ok, candidates} ->
        candidates
        |> Enum.sort_by(&{&1.priority || 5, if(&1.created_at, do: DateTime.to_unix(&1.created_at), else: 0), &1.id})
        |> Enum.find_value(queue, &queue_candidate(queue, &1, records, supervisor))

      _unavailable ->
        queue
    end
  end

  defp recover_inline_review(%{effects: %{inline_demos: true}} = queue, records) do
    Enum.find_value(records, fn
      {{project, id}, %{status: :review_pending, checkpoint: checkpoint}} ->
        with true <- project == queue.scope.tracker.project_slug and uuid?(id),
             false <- Map.has_key?(queue.history, id),
             {:ok, %{"mode" => mode}} <- InternalReviewVideo.decode(checkpoint),
             scope = %{queue.scope | issue_id: id},
             {:ok, item} <- Linear.read(scope) do
          workspace = Path.join(queue.workspace, "pilot@" <> id)
          child = %{queue | mode: mode, scope: scope, workspace: workspace, item: item, history: %{}}
          finish_queue_run(queue, publish_inline_review(child))
        else
          _skip -> nil
        end

      _other ->
        nil
    end)
  end

  defp recover_inline_review(_queue, _records), do: nil

  defp queue_candidate(queue, issue, records, supervisor) do
    scope = %{queue.scope | issue_id: issue.id}
    workspace = Path.join(queue.workspace, "pilot@" <> (issue.id || ""))

    with true <- uuid?(issue.id) and issue.dispatchable and after_cutover?(issue.created_at, queue.queue_since),
         false <- Map.has_key?(records, {scope.tracker.project_slug, issue.id}) or File.exists?(workspace),
         mode when not is_nil(mode) <- Enum.find(@demo_modes, &jira_description?(issue.description, jira_url(&1))),
         {:ok, item} <- Linear.read(scope),
         child = %{queue | scope: scope, mode: mode, workspace: workspace, history: %{}},
         true <- eligible?(child, item) do
      finish_queue_run(queue, observe(child, supervisor, {:ok, item}))
    else
      _skip -> nil
    end
  end

  defp finish_queue_run(queue, %{reason: :pilot_lease_unresolved} = current) do
    {_, blocked} = rows(current)
    %{reset_queue_run(queue) | reason: :pilot_queue_recovery_blocked, history: Map.merge(queue.history, blocked)}
  end

  defp finish_queue_run(queue, %{reason: reason} = current)
       when reason in [:pilot_start_transition_unconfirmed, :pilot_review_transition_unconfirmed] do
    now = System.monotonic_time(:millisecond)
    deadline = queue.transition_observation_until || now + @transition_observation_window_ms

    if now < deadline do
      %{queue | current: current, transition_observation_until: deadline}
    else
      archive_queue_run(queue, stop(current, reason))
    end
  end

  defp finish_queue_run(queue, %{reason: reason} = current) when is_nil(reason) or reason == :pilot_demo_pending do
    %{queue | current: current, transition_observation_until: nil}
  end

  defp finish_queue_run(queue, current) do
    archive_queue_run(queue, current)
  end

  defp archive_queue_run(queue, current) do
    {_, blocked} = rows(current)
    history = Map.merge(queue.history, blocked) |> Enum.sort_by(fn {_id, row} -> row.blocked_at end, {:desc, DateTime}) |> Enum.take(24)
    %{reset_queue_run(queue) | history: Map.new(history)}
  end

  defp reset_queue_run(queue), do: %{queue | current: nil, provider_retry: nil, provider_retries: %{}, transition_observation_until: nil}

  defp after_cutover?(_created, nil), do: true
  defp after_cutover?(%DateTime{} = created, cutoff), do: DateTime.compare(created, cutoff) != :lt
  defp after_cutover?(_unknown, _cutoff), do: false

  @spec rows(t()) :: {map(), map()}
  def rows(%__MODULE__{mode: :queue, current: nil, history: history}), do: {%{}, history}

  def rows(%__MODULE__{mode: :queue, current: current, history: history}) do
    {running, blocked} = rows(current)
    {running, Map.merge(history, blocked)}
  end

  def rows(%__MODULE__{item: %{issue: issue}, task: %Task{}} = pilot) do
    {provider, message} = running_phase(pilot)

    entry = %{
      identifier: issue.identifier,
      issue: issue,
      provider: provider,
      workspace_path: pilot.workspace,
      session_id: nil,
      codex_app_server_pid: nil,
      codex_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      started_at: pilot.started_at,
      last_codex_timestamp: pilot.started_at,
      last_codex_message: message,
      last_codex_event: :internal_phase
    }

    {%{issue.id => entry}, %{}}
  end

  def rows(%__MODULE__{mode: :project, provider_retry: %{}}), do: {%{}, %{}}

  def rows(%__MODULE__{item: %{issue: issue}, reason: reason} = pilot) when is_atom(reason) and not is_nil(reason) do
    entry = %{
      identifier: issue.identifier,
      issue: issue,
      workspace_path: pilot.workspace,
      error: reason |> Atom.to_string() |> String.replace("_", " "),
      blocked_at: pilot.started_at || DateTime.utc_now()
    }

    {%{}, %{issue.id => entry}}
  end

  def rows(_pilot), do: {%{}, %{}}

  @spec retry_rows(t()) :: map()
  def retry_rows(%__MODULE__{current: %{item: %{issue: issue}, workspace: workspace}, provider_retry: %{} = retry}),
    do: retry_row(issue, workspace, retry)

  def retry_rows(%__MODULE__{mode: :project, item: %{issue: issue}, workspace: workspace, provider_retry: %{} = retry}),
    do: retry_row(issue, workspace, retry)

  def retry_rows(_pilot), do: %{}

  defp retry_row(issue, workspace, retry) do
    row = %{
      attempt: retry.attempt,
      due_at_ms: retry.due_at_ms,
      error: retry.error |> Atom.to_string() |> String.replace("_", " "),
      identifier: issue.identifier,
      issue_url: issue.url,
      workspace_path: workspace
    }

    %{issue.id => row}
  end

  defp running_phase(%{prepared: nil, run: %{phase: :planning}}), do: {:gemini, "Gemini is planning"}
  defp running_phase(%{prepared: nil, run: %{phase: :implementation}}), do: {:codex, "Codex is preparing the implementation"}
  defp running_phase(%{prepared: nil, run: %{phase: :review}}), do: {:claude, "Claude Code is reviewing the diff"}
  defp running_phase(%{prepared: nil, run: %{phase: :code_complete}}), do: {nil, "Publishing approved review and QA evidence"}
  defp running_phase(%{prepared: nil, run: %{phase: :review_monitoring}}), do: {nil, "Checking pull request reviews"}
  defp running_phase(%{prepared: nil, run: %{phase: :ready_for_test}}), do: {nil, "Checking Ready for Test gates"}
  defp running_phase(%{prepared: nil, mode: :scope_fixture}), do: {:codex, "Codex is assessing the unclear scope"}

  defp running_phase(%{mode: :project, prepared: nil, run: %{phase: phase}}) do
    providers = %{
      understanding: :gemini,
      investigation: :gemini,
      planning: :gemini,
      implementation: :codex,
      validation: nil,
      review: :claude,
      demo: :gemini
    }

    provider = providers[phase]
    {provider, "Project phase: #{phase}"}
  end

  defp running_phase(%{prepared: nil, run: %{phase: phase}, mode: :api_demo}) when phase in [:demo, :human_review],
    do: {:gemini, "Gemini is producing the Bruno demos"}

  defp running_phase(%{prepared: nil, run: %{phase: phase}}) when phase in [:demo, :human_review],
    do: {:gemini, "Gemini is producing the browser demo"}

  defp running_phase(%{engineering: true, prepared: %{attempt: %{phase: phase}}}),
    do: {nil, "Local verification: #{phase}"}

  defp running_phase(%{prepared: prepared}) do
    {prepared.decision.target.provider, "Internal phase: #{prepared.attempt.phase}"}
  end

  defp observe(%{reason: :pilot_start_transition_unconfirmed} = pilot, supervisor, {:ok, item}) do
    observe_start(%{pilot | item: item}, item, supervisor)
  end

  defp observe(%{reason: :pilot_restore_pending} = pilot, supervisor, {:ok, item}) do
    pilot = %{pilot | item: item}
    scope = journal_scope(pilot)

    with true <- eligible?(pilot, item) or (pilot.engineering and item.state_id == pilot.scope.progress_id),
         {:ok, %{status: :ready, lease: nil} = record} <- InternalAdmission.lookup(pilot.journal, scope),
         {:ok, observation} <- checkpoint_observation(pilot, item),
         {:ok, run} <- InternalCheckpoint.restore(record, observation),
         true <- not pilot.engineering or item.state_id == pilot.scope.progress_id or run.generation == 0,
         {:ok, pilot} <- restore_handoffs(pilot, run),
         :ok <- InternalAdmission.resume(pilot.journal, scope, {run.run_id, run.generation}) do
      log(pilot, "restored phase=#{run.phase} generation=#{run.generation}")
      pilot = %{pilot | run: run, source: source(item), reason: nil}

      if pilot.engineering and item.state_id != pilot.scope.progress_id do
        begin_work(pilot, supervisor)
      else
        launch_phase(pilot, supervisor)
      end
    else
      _unconfirmed -> stop(pilot, :pilot_checkpoint_unconfirmed)
    end
  end

  defp observe(%{reason: :pilot_engineering_review_pending} = pilot, _supervisor, {:ok, item}) do
    pilot = %{pilot | item: item}
    scope = journal_scope(pilot)

    if review_observed?(pilot) do
      confirm_review(pilot)
    else
      with true <- item.state_id == pilot.scope.progress_id,
           {:ok, %{status: :review_pending} = record} <- InternalAdmission.lookup(pilot.journal, scope),
           {:ok, observation} <- checkpoint_observation(pilot, item),
           {:ok, run} <- InternalCheckpoint.restore(record, observation),
           {:ok, pilot} <- restore_handoffs(pilot, run) do
        advance_review(%{pilot | run: run, source: source(item)})
      else
        _unconfirmed -> stop(pilot, :pilot_checkpoint_unconfirmed)
      end
    end
  end

  defp observe(%{effects: %{inline_demos: true}, reason: :pilot_review_transition_unconfirmed} = pilot, _supervisor, {:ok, item}),
    do: publish_inline_review(%{pilot | item: item})

  defp observe(%{reason: :pilot_workpad_unconfirmed} = pilot, supervisor, {:ok, item}),
    do: observe(%{pilot | reason: nil}, supervisor, {:ok, item})

  defp observe(pilot, supervisor, {:ok, item}) do
    pilot = %{pilot | item: item}

    cond do
      review_observed?(pilot) -> confirm_review(pilot)
      pilot.reason == :pilot_demo_pending and eligible?(pilot, item) -> launch_demo(pilot, supervisor)
      pilot.reason == :pilot_demo_pending -> stop(pilot, :pilot_issue_changed)
      pilot.reason != nil -> pilot
      current_source?(pilot, item) -> dispatch_observed(pilot, supervisor)
      pilot.source != nil -> stop(pilot, :pilot_issue_changed)
      true -> pilot
    end
  end

  defp observe(%{source: nil} = pilot, _supervisor, {:error, _reason}), do: pilot
  defp observe(%{reason: reason} = pilot, _supervisor, {:error, _reason}) when not is_nil(reason), do: pilot
  defp observe(pilot, _supervisor, {:error, _reason}), do: stop(pilot, :pilot_linear_read_failed)

  defp review_observed?(pilot) do
    pilot.item.state_id == pilot.scope.review_id and pilot.task == nil and
      pilot.reason not in [:pilot_lease_unresolved, :pilot_journal_unavailable]
  end

  defp dispatch_observed(%{task: %Task{}} = pilot, _supervisor), do: pilot
  defp dispatch_observed(%{run: nil} = pilot, supervisor), do: start_run(pilot, pilot.item, supervisor)
  defp dispatch_observed(pilot, supervisor), do: launch_phase(pilot, supervisor)

  defp eligible?(%{mode: :project} = pilot, item) do
    InternalProject.eligible?(pilot, item) and
      if(pilot.source, do: same_project_input?(source(item), pilot.source), else: start_state?(item.issue.state))
  end

  defp eligible?(pilot, item) do
    jira_description?(candidate_source_line(pilot, item), jira_url(pilot.mode)) and
      if(pilot.source, do: source(item) == pilot.source, else: start_state?(item.issue.state))
  end

  defp candidate_source_line(%{run: %{review_feedback: %{reworking: true}}}, item),
    do: hd(String.split(item.issue.description || "", "\n", parts: 2))

  defp candidate_source_line(_pilot, item), do: item.issue.description

  defp source(item), do: {item.team_id, item.state_id, item.issue.title, item.issue.description}

  defp same_project_input?({team, state, title, current}, {team, state, title, original}) when is_binary(original),
    do: InternalProjectProgress.source(current) == InternalProjectProgress.source(original)

  defp same_project_input?(_current, _original), do: false

  defp start_run(pilot, item, supervisor) do
    scope = journal_scope(pilot)

    case InternalAdmission.lookup(pilot.journal, scope) do
      {:ok, nil} -> admit(pilot, item, scope, supervisor)
      {:ok, _prior} -> stop(pilot, :pilot_parked_after_restart)
      {:error, _error} -> %{pilot | reason: :pilot_journal_unavailable}
    end
  end

  defp admit(pilot, item, scope, supervisor) do
    run_id = unique_id()

    with {:ok, %{revision: requirements, source_revision: source_revision}} <- requirements(pilot, item),
         {:ok, policy} <- engineering_policy(pilot),
         {_repository, policy_revision} <- EngineeringPolicy.identity(policy),
         :ok <- File.mkdir(pilot.workspace),
         :ok <- seed_workspace(pilot),
         {:ok, workspace_id} <- Worker.workspace_id(pilot.worker, pilot.workspace),
         {:ok, run} <-
           InternalWorkflow.new(%{
             run_id: run_id,
             issue_id: elem(scope, 1),
             project_id: elem(scope, 0),
             requirements_revision: requirements,
             policy_revision: policy_revision,
             engineering_policy: policy,
             independent_review: pilot.mode != :codex,
             owner_id: owner_id(pilot),
             source_revision: if(pilot.recoverable, do: source_revision)
           }),
         {:ok, checkpoint} <- InternalCheckpoint.encode(run),
         :ok <- InternalAdmission.admit(pilot.journal, scope, run_id, workspace_id, checkpoint) do
      log(pilot, "admitted verified Jira requirements")
      begin_work(%{pilot | run: run, source: source(item)}, supervisor)
    else
      _error -> stop(pilot, :pilot_admission_failed)
    end
  end

  defp begin_work(%{scope: %{progress_id: nil}} = pilot, supervisor), do: launch_phase(pilot, supervisor)

  defp begin_work(pilot, supervisor) do
    with {:ok, item} <- Linear.read(pilot.scope),
         true <- eligible?(pilot, item) and source_still_bound?(pilot, item) do
      response = Linear.move_to_progress(pilot.scope)
      log(pilot, "requested In Progress result=#{inspect(response)}")
      observe(%{pilot | reason: :pilot_start_transition_unconfirmed}, supervisor, Linear.read(pilot.scope))
    else
      _changed_or_unavailable -> stop(pilot, :pilot_start_source_unconfirmed)
    end
  end

  defp observe_start(pilot, item, supervisor) do
    expected = put_elem(pilot.source, 1, pilot.scope.progress_id)
    current = source(item)

    cond do
      current == expected and item.issue.state == "In Progress" and source_still_bound?(pilot, item) ->
        log(pilot, "confirmed state=In Progress")
        launch_phase(%{pilot | reason: nil, source: expected}, supervisor)

      current == pilot.source ->
        pilot

      true ->
        stop(pilot, :pilot_issue_changed)
    end
  end

  defp seed_workspace(%{mode: :project} = pilot), do: InternalProject.seed(pilot)
  defp seed_workspace(%{mode: :fixture}), do: :ok
  defp seed_workspace(%{workspace: workspace, mode: mode}), do: Repository.seed(workspace, mode)

  defp launch_phase(%{mode: :project, proposal: nil} = pilot, supervisor) do
    case InternalProject.publish_progress(pilot) do
      :ok ->
        phase = pilot.run.phase
        task = Task.Supervisor.async_nolink(supervisor, fn -> {:proposal, phase, InternalProject.stage(pilot)} end)
        %{pilot | prepared: nil, task: task, started_at: DateTime.utc_now(), reason: nil}

      {:error, reason} ->
        %{pilot | reason: reason}
    end
  end

  defp launch_phase(%{mode: :project} = pilot, supervisor), do: launch_worker(pilot, supervisor)

  defp launch_phase(%{mode: :scope_fixture, run: %{phase: :understanding} = run} = pilot, supervisor) do
    # A durable hold records the attempt before calling the model. An interrupted
    # advisory classification is never replayed for this registration.
    with {:ok, %{description: text}} <- requirements(pilot, pilot.item),
         true <- AgentRouting.scope_unclear?(pilot.item.issue, text),
         :ok <- InternalAdmission.hold(pilot.journal, journal_scope(pilot), {run.run_id, run.generation}, :parked) do
      launch_external(pilot, supervisor, :codex, fn ->
        {:scope_assessment, Repository.classify_scope(pilot.workspace, text)}
      end)
    else
      _unconfirmed -> stop(pilot, :pilot_evidence_unconfirmed)
    end
  end

  defp launch_phase(%{engineering: true, run: %{phase: :implementation}, proposal: nil} = pilot, supervisor) do
    with %{summary: summary} <- pilot.plan,
         {:ok, correction} <- correction_handoff(pilot) do
      handoff = %{plan: summary, correction: correction}
      launch_provider(pilot, supervisor, :codex, fn -> Repository.propose(pilot.workspace, handoff, pilot.mode) end)
    else
      _unconfirmed -> stop(pilot, :pilot_evidence_unconfirmed)
    end
  end

  defp launch_phase(%{engineering: true, run: %{phase: :demo}, demo_evidence: nil} = pilot, supervisor) do
    launch_demo(pilot, supervisor)
  end

  defp launch_phase(%{mode: mode, run: %{phase: :planning}, plan: nil, workspace: workspace} = pilot, supervisor)
       when mode in @independent_modes do
    launch_provider(pilot, supervisor, :gemini, fn -> Providers.plan(workspace, mode) end)
  end

  defp launch_phase(%{mode: mode, run: %{phase: :implementation}, proposal: nil, workspace: workspace} = pilot, supervisor)
       when mode in [:codex | @independent_modes] do
    plan_summary = if pilot.plan, do: pilot.plan.summary
    launch_provider(pilot, supervisor, :codex, fn -> Repository.propose(workspace, plan_summary, mode) end)
  end

  defp launch_phase(%{mode: mode, run: %{phase: :review, artifact: %{revision: revision}}, review: nil} = pilot, supervisor)
       when mode in @independent_modes do
    workspace = pilot.workspace

    case Repository.artifact(workspace, mode) do
      {:ok, %{revision: ^revision} = artifact} ->
        review = if pilot.engineering, do: &Providers.review_candidate/3, else: &Providers.review/3
        launch_provider(pilot, supervisor, :claude, fn -> review.(workspace, artifact, mode) end)

      _changed ->
        stop(pilot, :pilot_review_artifact_changed)
    end
  end

  defp launch_phase(pilot, supervisor), do: launch_worker(pilot, supervisor)

  defp launch_worker(pilot, supervisor) do
    routing = routing(pilot)

    case InternalDispatch.prepare(pilot.worker, pilot.journal, pilot.run, pilot.boot_id, pilot.workspace, routing) do
      {:ok, run, prepared} ->
        worker = pilot.worker
        lease = prepared.lease
        timeout = if pilot.mode == :project, do: 1_800_000, else: 15_000
        task = Task.Supervisor.async_nolink(supervisor, fn -> Worker.run(worker, lease, timeout) end)
        provider = if pilot.engineering, do: :local, else: prepared.decision.target.provider
        log(pilot, "started phase=#{prepared.attempt.phase} provider=#{provider}")
        %{pilot | run: run, prepared: prepared, task: task, started_at: DateTime.utc_now()}

      _deferred_or_failed ->
        stop(pilot, :pilot_dispatch_blocked)
    end
  end

  defp launch_provider(pilot, supervisor, provider, run) do
    launch_external(pilot, supervisor, provider, fn -> {:provider, pilot.run.phase, run.()} end)
  end

  defp launch_demo(pilot, supervisor) do
    %{workspace: workspace, mode: mode, run: %{artifact: %{revision: revision}}} = pilot
    {client, runner} = if mode == :api_demo, do: {"bruno", pilot.demo_runner}, else: {"browser", pilot.frontend_runner}
    log(pilot, "selected demo client=#{client}")
    launch_external(pilot, supervisor, :gemini, fn -> {:demo, Providers.demo(workspace, revision, runner, mode)} end)
  end

  defp launch_external(pilot, supervisor, provider, run) do
    case authorize_external(pilot, provider) do
      :ok ->
        task = Task.Supervisor.async_nolink(supervisor, run)
        log(pilot, "started authenticated provider=#{provider} phase=#{pilot.run.phase}")
        %{pilot | prepared: nil, task: task, started_at: DateTime.utc_now(), reason: nil}

      :error ->
        stop(pilot, :pilot_provider_unavailable)
    end
  end

  defp authorize_external(%{engineering: true} = pilot, provider) do
    {provider_for_phase, capability, _script} = Map.fetch!(@phase_specs, pilot.run.phase)
    routing = routing(pilot, provider_for_phase, capability, nil)

    with {:ok, workspace_id} <- Worker.workspace_id(pilot.worker, pilot.workspace),
         request = %{routing.request | workspace_id: workspace_id},
         availability = external_availability(routing.availability, provider),
         {:ok, %{target: %{provider: ^provider}}} <- AgentRouter.route(request, routing.profiles, availability) do
      :ok
    else
      _denied -> :error
    end
  end

  defp authorize_external(_pilot, _provider), do: :ok

  defp external_availability(availability, provider) do
    executable = %{gemini: "agy", codex: "codex", claude: "claude"}[provider]
    if System.find_executable(executable), do: availability, else: %{availability | identities: %{}}
  end

  defp settle_observed(pilot, observed, config) do
    with true <- pinned(config) == pilot.config,
         :ok <- capture_native_output(pilot),
         {:ok, item} <- Linear.read(pilot.scope),
         true <- eligible?(pilot, item),
         true <- source_still_bound?(pilot, item),
         {:ok, next, directive} <-
           InternalDispatch.settle(pilot.worker, pilot.journal, pilot.run, pilot.prepared, observed, fn -> verify(pilot) end) do
      advance(%{pilot | run: next, item: item}, directive)
    else
      _error -> stop(pilot, :pilot_worker_settlement_blocked)
    end
  end

  defp capture_native_output(%{mode: :project, run: %{phase: :validation}, prepared: prepared} = pilot) do
    with {:ok, logs} <- Worker.stderr(pilot.worker, prepared.lease), do: InternalProject.capture(pilot, logs)
  end

  defp capture_native_output(_pilot), do: :ok

  defp advance(%{mode: :project} = pilot, :dispatch), do: %{pilot | proposal: nil}

  defp advance(%{engineering: true, run: run} = pilot, :dispatch) do
    case restore_handoffs(pilot, run) do
      {:ok, restored} -> %{restored | proposal: nil}
      _unconfirmed -> stop(pilot, :pilot_evidence_unconfirmed)
    end
  end

  defp advance(pilot, :dispatch), do: pilot
  defp advance(%{engineering: true} = pilot, {:park, :human_review}), do: advance_review(pilot)
  defp advance(%{mode: mode} = pilot, {:park, :human_review}) when mode in @demo_modes, do: %{pilot | reason: :pilot_demo_pending}
  defp advance(pilot, {:park, :human_review}), do: advance_review(pilot)
  defp advance(pilot, {:park, reason}), do: %{pilot | reason: reason}
  defp advance(pilot, :retry), do: stop(pilot, :pilot_retry_requires_inspection)

  defp advance_review(%{effects: %{inline_demos: true}} = pilot) do
    scope = journal_scope(pilot)

    with {:ok, item} <- Linear.read(pilot.scope),
         true <- current_source?(pilot, item),
         {:ok, description} <- review_description(pilot, item),
         revision = pilot.run.artifact.revision,
         intent = InternalReviewVideo.encode(pilot.scope, item, pilot.mode, revision, description),
         {:ok, _decoded} <- InternalReviewVideo.decode(intent),
         :ok <- stage_inline_intent(pilot, scope, intent) do
      publish_inline_review(%{pilot | item: item})
    else
      _unconfirmed -> %{pilot | reason: :pilot_review_source_changed}
    end
  end

  defp advance_review(pilot) do
    # Park first and re-read before the sole mutation attempt.
    with {:ok, item} <- Linear.read(pilot.scope),
         true <- eligible?(pilot, item),
         true <- source_still_bound?(pilot, item),
         {:ok, description} <- review_description(pilot, item) do
      log(pilot, "verified all phases; projecting Human Review")
      response = Linear.move_to_review(pilot.scope, description)

      case Linear.read(pilot.scope) do
        {:ok, %{state_id: id} = item} when id == pilot.scope.review_id ->
          log(pilot, "confirmed state=Human Review")
          confirm_review(%{pilot | item: item})

        _unconfirmed ->
          log(pilot, "Human Review projection unconfirmed result=#{inspect(response)}")
          %{pilot | reason: :pilot_review_transition_unconfirmed}
      end
    else
      _changed -> %{pilot | reason: :pilot_review_source_changed}
    end
  end

  defp stage_inline_intent(%{recoverable: true} = pilot, scope, intent) do
    with {:ok, checkpoint} <- InternalCheckpoint.encode(pilot.run),
         {:ok, decoded} <- Jason.decode(intent) do
      envelope = Jason.encode!(Map.put(decoded, "workflow_checkpoint", checkpoint))

      InternalAdmission.stage_checkpoint_review(
        pilot.journal,
        scope,
        {pilot.run.run_id, pilot.run.generation},
        checkpoint,
        envelope
      )
    end
  end

  defp stage_inline_intent(pilot, scope, intent),
    do: InternalAdmission.stage_review(pilot.journal, scope, {pilot.run.run_id, pilot.run.generation}, intent)

  defp publish_inline_review(pilot) do
    scope = journal_scope(pilot)

    with {:ok, %{status: :review_pending, checkpoint: checkpoint} = record} <- InternalAdmission.lookup(pilot.journal, scope),
         {:ok, %{"revision" => revision, "mode" => mode} = intent} <- InternalReviewVideo.decode(checkpoint),
         true <- mode == pilot.mode,
         current? = fn -> inline_candidate_current?(pilot, record.workspace_id, revision) end,
         {:ok, item} <- InternalReviewVideo.publish(pilot.scope, intent, current?),
         :ok <- confirm_review_record(pilot, scope, record) do
      log(pilot, "confirmed native demo and state=Human Review")
      %{pilot | item: item, reason: :human_review}
    else
      {:error, reason} -> %{pilot | reason: reason}
      _unconfirmed -> %{pilot | reason: :pilot_review_evidence_unconfirmed}
    end
  end

  defp inline_candidate_current?(pilot, workspace_id, revision) do
    with {:ok, ^workspace_id} <- Worker.workspace_id(pilot.worker, pilot.workspace),
         {:ok, %{revision: ^revision}} <- observe_candidate(pilot) do
      true
    else
      _changed -> false
    end
  end

  defp confirm_review(pilot) do
    scope = journal_scope(pilot)

    with {:ok, record} <- InternalAdmission.lookup(pilot.journal, scope),
         :ok <- verify_review_observation(pilot, record),
         :ok <- confirm_review_record(pilot, scope, record) do
      %{pilot | reason: :human_review}
    else
      {:error, :pilot_review_evidence_unconfirmed} -> %{pilot | reason: :pilot_review_evidence_unconfirmed}
      {:error, _reason} -> %{pilot | reason: :pilot_journal_unavailable}
    end
  end

  defp confirm_review_record(pilot, scope, %{status: :review_pending, run_id: run_id, generation: generation}) do
    InternalAdmission.confirm_review(pilot.journal, scope, {run_id, generation})
  end

  defp confirm_review_record(_pilot, _scope, _record), do: :ok

  defp verify_review_observation(%{recoverable: true} = pilot, record) do
    with {:ok, observation} <- checkpoint_observation(pilot, pilot.item),
         {:ok, %{demo_ref: demo} = run} when is_binary(demo) <- InternalCheckpoint.restore(record, observation),
         {:ok, restored} <- restore_handoffs(pilot, run),
         :ok <- verify_engineering_projection(restored, run) do
      :ok
    else
      _unconfirmed -> {:error, :pilot_review_evidence_unconfirmed}
    end
  end

  defp verify_review_observation(%{mode: :fixture}, _record), do: :ok

  defp verify_review_observation(pilot, %{status: status}) when status in [:review_pending, :human_review] do
    with {:ok, artifact} <- Repository.artifact(pilot.workspace, pilot.mode),
         body when is_binary(body) <- pilot.item.issue.description,
         true <- Repository.review_observed?(body, artifact),
         true <- pilot.mode not in @independent_modes or Providers.observed?(body, artifact.revision),
         true <- demos_observed?(pilot.mode, body) do
      :ok
    else
      _unconfirmed -> {:error, :pilot_review_evidence_unconfirmed}
    end
  end

  defp verify_review_observation(_pilot, _record), do: {:error, :pilot_review_evidence_unconfirmed}

  defp observe_review_checkpoint(pilot) do
    with {:ok, item} <- Linear.read(pilot.scope),
         true <- item.state_id in [pilot.scope.review_id, pilot.scope.ready_id],
         {:ok, %{status: :human_review} = record} <- InternalAdmission.lookup(pilot.journal, journal_scope(pilot)),
         {:ok, observed} <- checkpoint_observation(pilot, item),
         {:ok, run} <- InternalCheckpoint.restore(record, observed),
         {:ok, restored} <- restore_handoffs(%{pilot | item: item}, run),
         :ok <- verify_engineering_projection(restored, run) do
      {:ok, run, observed, item}
    else
      _unconfirmed -> {:error, :review_package_unconfirmed}
    end
  end

  defp maybe_publish(%{effects: %{publisher: runner, attempted: nil}, task: nil} = pilot, supervisor)
       when is_binary(runner) do
    case observe_review_checkpoint(pilot) do
      {:ok, %{phase: :code_complete, qa_feedback: nil, publication: %{id: id}} = run, _observed, item} ->
        task =
          Task.Supervisor.async_nolink(supervisor, fn ->
            {:publication, InternalPublication.run(run, pilot.workspace, runner, pilot.journal.root)}
          end)

        log(pilot, "started publication for approved package")
        effects = %{pilot.effects | attempted: id}
        %{pilot | run: run, item: item, task: task, started_at: DateTime.utc_now(), effects: effects, prepared: nil}

      _unconfirmed ->
        pilot
    end
  end

  defp maybe_publish(pilot, _supervisor), do: pilot

  defp finish_publication(pilot, result, config) do
    case observe_review_checkpoint(pilot) do
      {:ok, %{qa_feedback: report} = run, _observed, item} when not is_nil(report) ->
        %{pilot | run: run, item: item, reason: :review_monitoring}

      _unconfirmed ->
        settle_publication(pilot, result, config)
    end
  end

  defp interrupt_publication_for_qa(%{task: %Task{} = task, run: %{phase: :code_complete}} = pilot) do
    case observe_review_checkpoint(pilot) do
      {:ok, %{qa_feedback: report} = run, _observed, item} when not is_nil(report) ->
        Task.shutdown(task, :brutal_kill)
        log(pilot, "interrupted publication for authenticated QA feedback")
        %{pilot | task: nil, run: run, item: item, reason: :review_monitoring}

      _unconfirmed ->
        pilot
    end
  end

  defp interrupt_publication_for_qa(pilot), do: pilot

  defp settle_publication(pilot, {:ok, observation}, config) do
    with true <- pinned(config) == pilot.config,
         {:ok, _run, current, item} <- observe_review_checkpoint(pilot),
         event = {:published, observation},
         {:ok, next} <- InternalCheckpoint.transition(pilot.journal, journal_scope(pilot), current, event) do
      log(pilot, "confirmed reviewers and Jira QA evidence")
      %{pilot | run: next, item: item, reason: :review_monitoring}
    else
      _unconfirmed -> %{pilot | reason: :publication_package_unconfirmed}
    end
  end

  defp settle_publication(pilot, {:error, reason}, _config), do: %{pilot | reason: reason}

  defp maybe_monitor(%{effects: %{monitor: runner, poll_after: due}, task: nil} = pilot, supervisor)
       when is_binary(runner) do
    if System.monotonic_time(:millisecond) >= due do
      start_monitor(pilot, supervisor, runner)
    else
      pilot
    end
  end

  defp maybe_monitor(pilot, _supervisor), do: pilot

  defp start_monitor(pilot, supervisor, runner) do
    due = System.monotonic_time(:millisecond) + pilot.effects.poll_delay
    pilot = %{pilot | effects: %{pilot.effects | poll_after: due}}

    with {:ok, run, _observed, item} <- observe_monitor_checkpoint(pilot),
         true <- monitorable?(run, pilot.effects) do
      task =
        Task.Supervisor.async_nolink(supervisor, fn ->
          {:review_monitor, monitor_step(run, pilot.workspace, runner, pilot.effects.readiness)}
        end)

      %{pilot | run: run, item: item, task: task, prepared: nil, started_at: DateTime.utc_now()}
    else
      false -> pilot
      _unconfirmed -> defer_monitor(%{pilot | reason: :review_observation_unconfirmed}, true)
    end
  end

  defp monitorable?(run, effects) do
    run.phase in [:review_monitoring, :ready_for_test] or
      (not is_nil(run.qa_feedback) and is_binary(effects.readiness))
  end

  defp monitor_step(%{qa_feedback: %{id: _id}} = run, workspace, _runner, readiness) when is_binary(readiness),
    do: {:qa_projection, InternalReadiness.project_qa(run, workspace, readiness)}

  defp monitor_step(%{qa_feedback: feedback}, _workspace, _runner, readiness)
       when not is_nil(feedback) and is_binary(readiness), do: {:qa_prepare, feedback}

  defp monitor_step(%{publication: %{readiness: %{withdrawn: true}}} = run, workspace, _runner, readiness),
    do: {:withdrawal, InternalReadiness.withdraw(run, workspace, readiness)}

  defp monitor_step(%{phase: :ready_for_test} = run, workspace, _runner, readiness),
    do: {:drift, InternalReadiness.observe(run, workspace, readiness)}

  defp monitor_step(%{publication: %{readiness: _proof}} = run, workspace, _runner, readiness),
    do: {:ready_projection, InternalReadiness.project(run, workspace, readiness)}

  defp monitor_step(%{review_feedback: %{pending: pending}} = run, workspace, runner, _readiness) when not is_nil(pending),
    do: {:projection, InternalReviewMonitor.project(run, workspace, runner)}

  defp monitor_step(%{phase: :review_monitoring} = run, workspace, runner, readiness) do
    case InternalReviewMonitor.observe(run, workspace, runner) do
      {:ok, nil} when is_binary(readiness) -> {:readiness, InternalReadiness.observe(run, workspace, readiness)}
      result -> {:snapshot, result}
    end
  end

  defp monitor_step(_run, _workspace, _runner, _readiness), do: :waiting_for_publication

  defp finish_monitor(pilot, result, config) do
    next =
      with true <- pinned(config) == pilot.config,
           {:ok, run, observed, item} <- observe_monitor_checkpoint(pilot) do
        settle_monitor(%{pilot | run: run, item: item}, result, observed)
      else
        _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
      end

    failed? = next.reason in [:review_observation_unconfirmed, :review_projection_unconfirmed]
    if failed?, do: log(next, "review observation held reason=#{next.reason}")
    defer_monitor(next, failed?, monitor_idle(result))
  end

  defp monitor_idle({:readiness, {:ok, nil}}), do: 30_000
  defp monitor_idle({:drift, {:ok, %{} = _proof}}), do: 30_000
  defp monitor_idle(_result), do: 5_000

  defp defer_monitor(pilot, failed?, idle \\ 5_000) do
    delay = if failed?, do: min(pilot.effects.poll_delay * 3, 60_000), else: idle
    effects = %{pilot.effects | poll_delay: delay, poll_after: System.monotonic_time(:millisecond) + delay}
    %{pilot | effects: effects}
  end

  defp settle_monitor(pilot, {:snapshot, {:ok, nil}}, _observed), do: %{pilot | reason: :review_monitoring}
  defp settle_monitor(pilot, :waiting_for_publication, _observed), do: %{pilot | reason: :human_review}

  defp settle_monitor(pilot, {:qa_prepare, report}, observed) do
    id = digest(Jason.encode!([approval_id(report.binding), report.actor, report.text]))
    text = qa_findings(pilot.run, report.text)
    evidence = %{summary: text, revision: pilot.run.artifact.revision, verdict: "changes_requested", actor: report.actor}

    with {:ok, ref} <- save_evidence(pilot, :review, evidence),
         metadata = %{id: id, findings_ref: ref, description_sha256: digest(pilot.item.issue.description)},
         {:ok, next} <- monitor_transition(pilot, observed, {:prepare_qa, metadata}) do
      %{pilot | run: next, reason: :review_monitoring}
    else
      _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
    end
  end

  defp settle_monitor(pilot, {:qa_projection, :ok}, observed) do
    resume_correction(pilot, {:resume_qa, pilot.run.qa_feedback.id}, observed)
  end

  defp settle_monitor(pilot, {:readiness, {:ok, nil}}, _observed), do: %{pilot | reason: :review_monitoring}

  defp settle_monitor(pilot, {:readiness, {:ok, proof}}, observed) do
    with {:ok, ref} <- save_evidence(pilot, :readiness, proof.observation),
         proof = proof |> Map.delete(:observation) |> Map.put(:evidence_ref, ref),
         proof = Map.put(proof, :description_sha256, digest(pilot.item.issue.description)),
         {:ok, next} <- monitor_transition(pilot, observed, {:stage_readiness, proof}) do
      %{pilot | run: next, reason: :review_monitoring}
    else
      _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
    end
  end

  defp settle_monitor(pilot, {:ready_projection, :ok}, observed) do
    binding = pilot.run.publication.binding
    proof = %{id: pilot.run.publication.id, binding: binding, approvals: true, checks: true, threads: true, environment: true}

    with true <- pilot.item.state_id == pilot.scope.ready_id,
         {:ok, next} <- monitor_transition(pilot, observed, {:ready_for_test, proof}) do
      log(pilot, "confirmed Ready for Test and cleared correction labels")
      %{pilot | run: next, reason: :ready_for_test}
    else
      _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
    end
  end

  defp settle_monitor(pilot, {:drift, {:ok, %{} = _proof}}, _observed), do: %{pilot | reason: :ready_for_test}

  defp settle_monitor(pilot, {:drift, {:ok, nil}}, observed),
    do: settle_monitor(pilot, {:ready_projection, :drift}, observed)

  defp settle_monitor(pilot, {:ready_projection, :drift}, observed) do
    case monitor_transition(pilot, observed, :withdraw_readiness) do
      {:ok, next} -> %{pilot | run: next, reason: :review_monitoring}
      _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
    end
  end

  defp settle_monitor(pilot, {:withdrawal, :ok}, observed) do
    with true <- pilot.item.state_id == pilot.scope.review_id,
         {:ok, next} <- monitor_transition(pilot, observed, :confirm_withdrawal) do
      log(pilot, "withdrew Ready for Test; waiting for current gates")
      %{pilot | run: next, reason: :review_monitoring}
    else
      _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
    end
  end

  defp settle_monitor(pilot, {:snapshot, {:ok, feedback}}, observed) do
    evidence = %{summary: feedback.summary, revision: pilot.run.artifact.revision, verdict: "changes_requested"}

    with {:ok, ref} <- save_evidence(pilot, :review, evidence),
         feedback = feedback |> Map.put(:findings_ref, ref) |> Map.put(:description_sha256, digest(pilot.item.issue.description)),
         event = {:review_feedback, feedback},
         {:ok, next} <- InternalCheckpoint.transition(pilot.journal, journal_scope(pilot), observed, event) do
      log(pilot, "recorded requested review changes")
      %{pilot | run: next, reason: :review_monitoring}
    else
      _unconfirmed -> %{pilot | reason: :review_observation_unconfirmed}
    end
  end

  defp settle_monitor(pilot, {:projection, {:changed, feedback}}, observed),
    do: settle_monitor(pilot, {:snapshot, {:ok, feedback}}, observed)

  defp settle_monitor(%{run: %{review_feedback: %{pending: pending}}} = pilot, {:projection, :ok}, observed) do
    resume_correction(pilot, {:resume_review_feedback, pending.id}, observed)
  end

  defp settle_monitor(pilot, {:projection, _unconfirmed}, _observed), do: %{pilot | reason: :review_projection_unconfirmed}
  defp settle_monitor(pilot, _unconfirmed, _observed), do: %{pilot | reason: :review_observation_unconfirmed}

  defp monitor_transition(pilot, observed, event),
    do: InternalCheckpoint.transition(pilot.journal, journal_scope(pilot), observed, event)

  defp qa_findings(%{review_feedback: %{pending: %{summary: summary}}}, text),
    do: "QA report:\n#{text}\nPending review findings:\n#{summary}"

  defp qa_findings(_run, text), do: text

  defp resume_correction(pilot, event, observed) do
    with true <- pilot.item.state_id == pilot.scope.progress_id,
         {:ok, next} <-
           InternalCheckpoint.transition(
             pilot.journal,
             journal_scope(pilot),
             observed,
             event
           ),
         {:ok, restored} <- restore_handoffs(pilot, next) do
      log(pilot, "confirmed In Progress; resuming implementation")
      %{restored | run: next, source: source(pilot.item), reason: nil, proposal: nil, effects: %{pilot.effects | attempted: nil}}
    else
      _unconfirmed -> %{pilot | reason: :review_projection_unconfirmed}
    end
  end

  defp observe_monitor_checkpoint(pilot) do
    with {:ok, item} <- Linear.read(pilot.scope),
         true <- item.state_id in [pilot.scope.review_id, pilot.scope.progress_id, pilot.scope.ready_id],
         {:ok, %{status: :human_review} = record} <- InternalAdmission.lookup(pilot.journal, journal_scope(pilot)),
         {:ok, observed} <- checkpoint_observation(pilot, item),
         {:ok, run} <- InternalCheckpoint.restore(record, observed),
         true <- item.state_id != pilot.scope.progress_id or not is_nil(run.review_feedback) or not is_nil(run.qa_feedback),
         {:ok, restored} <- restore_handoffs(%{pilot | item: item}, run),
         :ok <- verify_engineering_projection(restored, run) do
      {:ok, run, observed, item}
    else
      _unconfirmed -> {:error, :review_package_unconfirmed}
    end
  end

  defp verify_engineering_projection(%{mode: :project} = pilot, run) do
    with body when is_binary(body) <- pilot.item.issue.description,
         {:ok, expected} <- review_description(%{pilot | run: run}, pilot.item) do
      if InternalReviewVideo.same_description?(body, expected), do: :ok, else: :error
    end
  end

  defp verify_engineering_projection(%{engineering: true} = pilot, run) do
    body = pilot.item.issue.description

    with true <- is_binary(body),
         [original, _rest] <- String.split(body, "\n", parts: 2),
         {:ok, expected} <- review_description(%{pilot | run: run}, %{issue: %{description: original}}),
         true <- String.trim_trailing(body) == String.trim_trailing(expected) do
      :ok
    else
      _unconfirmed -> :error
    end
  end

  defp verify_engineering_projection(_pilot, _run), do: :ok

  defp review_description(%{mode: :project} = pilot, item), do: InternalProject.description(pilot, item)

  defp review_description(%{mode: :fixture}, _item), do: {:ok, nil}

  defp review_description(%{run: %{artifact: %{revision: revision}}} = pilot, %{issue: %{description: description}})
       when is_binary(description) do
    with {:ok, %{revision: ^revision} = artifact} <- Repository.artifact(pilot.workspace, pilot.mode),
         {:ok, demo} <- demo_description(pilot, revision) do
      provider = if pilot.mode in @independent_modes, do: Providers.evidence(pilot.plan, pilot.review), else: ""
      evidence = if pilot.engineering, do: "\nEvidence SHA-256: " <> pilot.run.demo_ref <> "\n", else: ""
      original = if pilot.engineering, do: hd(String.split(String.trim(description), "\n", parts: 2)), else: description
      demo = if pilot.effects.inline_demos, do: InternalReviewVideo.embed(demo), else: demo
      {:ok, Repository.review_description(original, artifact, provider <> demo <> evidence, pilot.mode)}
    else
      _unverified -> {:error, :codex_pilot_unverified_artifact}
    end
  end

  defp review_description(_pilot, _item), do: {:error, :codex_pilot_unverified_artifact}
  defp demo_description(%{mode: :api_demo, demo_evidence: evidence}, revision), do: Inventory.demos(evidence, revision)

  defp demo_description(%{mode: mode, demo_evidence: evidence}, revision) when mode in [:ui_filter, :ui_sort],
    do: SymphonyElixir.InternalPilotFrontend.demo(evidence, revision)

  defp demo_description(_pilot, _revision), do: {:ok, ""}

  defp demos_observed?(:api_demo, body), do: Inventory.demos_observed?(body)
  defp demos_observed?(mode, body) when mode in [:ui_filter, :ui_sort], do: SymphonyElixir.InternalPilotFrontend.demo_observed?(body)
  defp demos_observed?(_mode, _body), do: true

  defp verify(%{mode: :project} = pilot), do: InternalProject.verify(pilot)

  defp verify(%{engineering: true} = pilot), do: verify_engineering(pilot)

  defp verify(%{mode: mode, run: %{phase: :planning, requirements_revision: requirements}, plan: %{revision: plan}})
       when mode in @independent_modes,
       do: {:planning, requirements, "gemini-plan:" <> plan, [criterion(mode)]}

  defp verify(%{mode: mode, run: %{phase: :planning, requirements_revision: revision}}),
    do: {:planning, revision, "jira:" <> jira_key(mode), [criterion(mode)]}

  defp verify(%{recoverable: true, run: %{phase: phase, requirements_revision: revision}})
       when phase in [:understanding, :investigation],
       do: {phase, revision, "fixture:" <> Atom.to_string(phase)}

  defp verify(%{mode: mode, workspace: workspace} = pilot) when mode in [:codex | @independent_modes] do
    case Repository.artifact(workspace, mode) do
      {:ok, artifact} -> verify_repository(pilot, artifact)
      {:error, _reason} -> nil
    end
  end

  defp verify(%{run: run, workspace: workspace}) do
    path = Path.join(workspace, "result.txt")
    size = byte_size(@expected)

    with {:ok, %File.Stat{type: :regular, size: ^size, links: 1}} <- File.lstat(path),
         {:ok, @expected} <- File.read(path) do
      verify_artifact(run, digest(@expected))
    else
      _invalid -> nil
    end
  end

  defp verify_repository(%{run: %{phase: :implementation, requirements_revision: requirements}}, %{revision: revision, ref: ref}),
    do: {:implementation, requirements, %{ref: ref, revision: revision}}

  defp verify_repository(%{mode: mode, run: %{phase: :validation} = run}, %{revision: revision, ref: path}),
    do: verify_validation(run, revision, path, criterion(mode), "offline-regression-tests")

  defp verify_repository(%{run: %{phase: :review, requirements_revision: requirements}, review: %{revision: revision}}, %{revision: revision}),
    do: {:review, requirements, revision, {:approved, "claude-review:" <> revision}}

  defp verify_repository(_pilot, _artifact), do: nil

  defp verify_artifact(%{phase: :implementation, requirements_revision: requirements}, revision),
    do: {:implementation, requirements, fixture_artifact(revision)}

  defp verify_artifact(%{phase: :validation, owner_id: owner, requirements_revision: requirements}, revision) when is_binary(owner),
    do: {:validation, requirements, revision, %{@criteria => "fixture-native-check"}}

  defp verify_artifact(%{phase: :validation} = run, revision),
    do: verify_validation(run, revision, "result.txt", @criteria, "fixture-content-check")

  defp verify_artifact(%{phase: :review, requirements_revision: requirements}, revision),
    do: {:review, requirements, revision, {:approved, "fixture-independent-review"}}

  defp verify_artifact(%{phase: :demo, requirements_revision: requirements}, revision),
    do: {:demo, requirements, revision, "fixture:verified-response"}

  defp verify_engineering(%{run: %{phase: phase, requirements_revision: revision}} = pilot)
       when phase in [:understanding, :investigation] do
    with {:ok, packet} <- requirements(pilot, pilot.item),
         true <- packet.revision == revision,
         {:ok, evidence} <- research_evidence(pilot, phase, packet),
         {:ok, ref} <- save_evidence(pilot, phase, evidence) do
      {phase, revision, ref}
    else
      _unconfirmed -> nil
    end
  end

  defp verify_engineering(%{run: %{phase: :planning, requirements_revision: revision}, plan: plan} = pilot) do
    case save_evidence(pilot, :plan, plan) do
      {:ok, ref} -> {:planning, revision, ref, [criterion(pilot.mode)]}
      _unconfirmed -> nil
    end
  end

  defp verify_engineering(pilot) do
    case observe_candidate(pilot) do
      {:ok, %{revision: _} = candidate} -> verify_candidate(pilot, candidate)
      _unconfirmed -> nil
    end
  end

  defp verify_candidate(%{run: %{phase: :implementation, requirements_revision: req, correction: correction} = run} = pilot, candidate) do
    repository = fixture_repository(pilot.mode)

    with {:ok, %{"base_revision" => base}} <- evidence(pilot, run, :investigation, run.investigation_ref),
         %{^repository => %{base: ^base}} <- candidate.heads,
         true <- is_nil(correction) or candidate != correction.artifact do
      {:implementation, req, candidate}
    else
      _unconfirmed -> nil
    end
  end

  defp verify_candidate(%{run: %{artifact: candidate, phase: :validation, requirements_revision: req}} = pilot, %{revision: rev} = candidate),
    do: {:validation, req, rev, %{criterion(pilot.mode) => "verified-native-regression"}}

  defp verify_candidate(
         %{run: %{artifact: candidate, phase: :review, requirements_revision: req}, review: review} = pilot,
         %{revision: rev} = candidate
       ) do
    with %{revision: ^rev, verdict: verdict} <- review,
         {:ok, ref} <- save_evidence(pilot, :review, review) do
      {:review, req, rev, {verdict, ref}}
    else
      _unconfirmed -> nil
    end
  end

  defp verify_candidate(%{run: %{artifact: candidate, phase: :demo, requirements_revision: req}} = pilot, %{revision: rev} = candidate) do
    with {:ok, _description} <- demo_description(pilot, rev),
         {:ok, ref} <- save_evidence(pilot, :demo, pilot.demo_evidence) do
      {:demo, req, rev, ref}
    else
      _unconfirmed -> nil
    end
  end

  defp verify_candidate(_pilot, _candidate), do: nil

  defp checkpoint_observation(pilot, item) do
    with {:ok, workspace_id} <- Worker.workspace_id(pilot.worker, pilot.workspace),
         {:ok, %{revision: requirements, source_revision: source_revision}} <- requirements(pilot, item),
         {:ok, policy} <- engineering_policy(pilot),
         {_repository, policy_revision} <- EngineeringPolicy.identity(policy),
         {:ok, artifact} <- observe_candidate(pilot) do
      {:ok,
       %{
         workspace_id: workspace_id,
         source_revision: source_revision,
         owner_id: owner_id(pilot),
         requirements_revision: requirements,
         policy_revision: policy_revision,
         artifact: artifact
       }}
    end
  end

  defp observe_candidate(%{mode: :project} = pilot), do: InternalProject.observe(pilot)

  defp observe_candidate(%{engineering: true} = pilot),
    do: Repository.observe_candidate(pilot.workspace, pilot.mode, fixture_repository(pilot.mode))

  defp observe_candidate(pilot), do: observed_fixture_artifact(pilot.workspace)

  defp observed_fixture_artifact(workspace) do
    case File.ls(workspace) do
      {:ok, []} -> {:ok, nil}
      {:ok, ["result.txt"]} -> read_fixture_artifact(workspace)
      _unexpected -> {:error, :pilot_artifact_unconfirmed}
    end
  end

  defp read_fixture_artifact(workspace) do
    path = Path.join(workspace, "result.txt")

    with {:ok, %File.Stat{type: :regular, links: 1, size: size}} when size == byte_size(@expected) <- File.lstat(path),
         {:ok, @expected} <- File.read(path) do
      {:ok, fixture_artifact(digest(@expected))}
    else
      _changed -> {:error, :pilot_artifact_unconfirmed}
    end
  end

  defp fixture_artifact(revision) do
    %{ref: "result.txt", revision: revision, heads: %{fixture_repository(:fixture) => %{base: digest(""), head: revision}}}
  end

  defp source_revision(item), do: digest(Jason.encode!([item.team_id, item.issue.title, item.issue.description]))

  defp owner_id(%{engineering: true, operator_profile: profile}), do: profile["viewer_id"]
  defp owner_id(%{recoverable: true}), do: "fixture-owner"
  defp owner_id(_pilot), do: nil

  defp requirements(%{mode: :project} = pilot, item), do: InternalProject.requirements(pilot, item)

  defp requirements(%{engineering: true, operator_profile: profile} = pilot, item) do
    link = jira_url(pilot.mode)
    config = %{agent: %{operator: profile, internal_pilot: elem(pilot.config, 0)}}
    issue = item.issue

    with true <- item.team_id == profile["team_id"],
         description when is_binary(description) <- issue.description,
         true <- jira_description?(registered_line(pilot.scope, item, description), link),
         {:ok, record} <- OperatorIntake.registered_source(config, issue.id, link),
         {:ok, %{description: text}} <- fetch_jira(link, pilot.mode) do
      source = record["source"]
      context = record["context"]
      fields = [source["id"], source["project"], source["url"], source["revision"]]
      revision = digest(Jason.encode!([fields, text, context]))
      source_revision = digest(Jason.encode!([issue.id, item.team_id, issue.title, revision]))

      {:ok,
       %{
         revision: revision,
         source_revision: source_revision,
         source: source,
         context: context,
         description: text
       }}
    else
      _unconfirmed -> {:error, :operator_source_unconfirmed}
    end
  end

  defp requirements(pilot, item) do
    with {:ok, %{description: text}} <- fetch_jira(item.issue.description, pilot.mode) do
      {:ok, %{revision: digest(text), source_revision: source_revision(item)}}
    end
  end

  defp registered_line(%{review_id: review, progress_id: progress, ready_id: ready}, %{state_id: state}, description)
       when state in [review, progress, ready] do
    hd(String.split(description, "\n", parts: 2))
  end

  defp registered_line(_scope, _item, description), do: description

  defp source_still_bound?(%{engineering: true, run: %{source_revision: revision}} = pilot, item),
    do: match?({:ok, %{source_revision: ^revision}}, requirements(pilot, item))

  defp source_still_bound?(_pilot, _item), do: true

  defp current_source?(pilot, item), do: eligible?(pilot, item) and source_still_bound?(pilot, item)

  defp research_evidence(_pilot, :understanding, packet) do
    {:ok, %{source: packet.source, acceptance: packet.description, owner_context: packet.context}}
  end

  defp research_evidence(pilot, :investigation, packet) do
    links = Regex.scan(~r{https://[^\s<>"]+}u, packet.context || "") |> List.flatten() |> Enum.uniq()

    with {:ok, base} <- Repository.baseline_revision(pilot.workspace) do
      {:ok,
       %{
         repository: fixture_repository(pilot.mode),
         baseline: Repository.context(pilot.mode),
         base_revision: base,
         checks: Repository.checks(pilot.mode),
         understanding: pilot.run.understanding_ref,
         references: Enum.map(links, &%{url: &1, status: "unverified"})
       }}
    end
  end

  defp save_evidence(pilot, kind, evidence), do: Evidence.put(pilot.journal.root, pilot.run, kind, evidence)

  defp evidence(pilot, run, kind, ref),
    do: Evidence.fetch(pilot.journal.root, run, kind, ref)

  defp restore_handoffs(%{mode: :project} = pilot, run), do: InternalProject.restore(pilot, run)

  defp restore_handoffs(%{engineering: true} = pilot, run) do
    with {:ok, handoffs} <- Evidence.handoffs(pilot.journal.root, run), do: {:ok, struct!(pilot, handoffs)}
  end

  defp restore_handoffs(pilot, _run), do: {:ok, pilot}

  defp correction_handoff(%{run: %{correction: nil}}), do: {:ok, nil}

  defp correction_handoff(%{run: %{correction: correction} = run} = pilot) do
    with {:ok, candidate} when candidate == correction.artifact <- observe_candidate(pilot),
         {:ok, %{diff: diff, revision: revision}} when revision == candidate.revision <- Repository.artifact(pilot.workspace, pilot.mode),
         {:ok, %{"verdict" => "changes_requested", "revision" => revision, "summary" => summary}}
         when revision == candidate.revision <- evidence(pilot, run, :review, correction.findings_ref) do
      {:ok, %{findings: summary, rejected_revision: revision, rejected_diff: diff}}
    else
      _unconfirmed -> {:error, :pilot_evidence_unconfirmed}
    end
  end

  defp verify_validation(run, revision, path, criterion, check_ref) do
    # Dispatch invokes this verifier only after the fixed validation command
    # succeeds and the lease is drained. The artifact was re-read above.
    receipt = %{
      binding: InternalWorkflow.engineering_binding(run),
      changed_paths: [path],
      checks: %{"fixture-regression" => %{status: :pass, ref: check_ref}},
      waivers: %{}
    }

    {:validation, run.requirements_revision, revision, %{criterion => check_ref}, receipt}
  end

  defp routing(%{mode: :project} = pilot), do: InternalProject.routing(pilot)

  defp routing(pilot) do
    {provider, capability, command} = phase_command(pilot)
    routing(pilot, provider, capability, command)
  end

  defp routing(%{mode: mode, run: run} = pilot, provider, capability, command) do
    alias_name = Atom.to_string(provider)
    scope = %{project: run.project_id, repositories: [fixture_repository(mode)], data_class: "synthetic", workspace_policy: "isolated"}
    access = if run.phase == :implementation, do: :write, else: :read

    profile = %Profile{
      id: alias_name,
      provider: provider,
      account_key: alias_name,
      scopes: [Map.put(scope, :access, access)],
      options: [%{model: profile_model(mode, run.phase), effort: nil, capabilities: [capability]}]
    }

    request = %Request{
      run_id: run.run_id,
      phase: run.phase,
      policy_version: run.policy_revision,
      requirements_revision: run.requirements_revision,
      workspace_id: "resolve-before-launch",
      scope: Map.put(scope, :access, access),
      profile_bindings: %{provider => alias_name},
      required_capabilities: [capability],
      independent_from: if(run.phase == :review, do: :codex)
    }

    availability = %Availability{
      now_ms: 0,
      identities: %{alias_name => %{status: :verified, account_key: alias_name, expires_at_ms: 1}},
      account_slots: %{{provider, alias_name} => %{running: 0, limit: 1}}
    }

    command_for = fn _target -> {:ok, command} end
    routing = %{request: request, profiles: [profile], availability: availability, command_for: command_for}
    native_routing(pilot, routing)
  end

  defp native_routing(%{engineering: true, mode: mode, run: %{phase: :validation, artifact: artifact}, image: image}, routing) do
    registry = %{
      "repository" => fixture_repository(mode),
      "image" => image,
      "scratch" => false,
      "verification" => "candidate-file-sha256",
      "checks" => %{"fixture-regression" => Repository.native_commands(mode)}
    }

    Map.put(routing, :native_validation, %{changed_paths: [artifact.ref], registry: registry})
  end

  defp native_routing(%{recoverable: true, run: %{phase: :validation}, image: image}, routing) do
    {_provider, _capability, script} = @phase_specs.validation

    registry = %{
      "repository" => fixture_repository(:fixture),
      "image" => image,
      "scratch" => false,
      "verification" => "file-sha256",
      "checks" => %{"fixture-regression" => [["/bin/sh", "-ec", script]]}
    }

    Map.put(routing, :native_validation, %{changed_paths: ["result.txt"], registry: registry})
  end

  defp native_routing(_pilot, routing), do: routing

  defp profile_model(mode, :planning) when mode in @independent_modes, do: Providers.gemini_model()
  defp profile_model(mode, :review) when mode in @independent_modes, do: "claude"
  defp profile_model(mode, :implementation) when mode in [:codex | @independent_modes], do: "codex"
  defp profile_model(_mode, _phase), do: "fixture"

  defp phase_command(%{engineering: true, mode: mode, run: %{phase: phase}, image: image})
       when phase in [:understanding, :investigation, :demo] do
    {provider, capability, _script} = Map.fetch!(@phase_specs, phase)
    {provider, capability, Repository.command(:planning, image, nil, mode)}
  end

  defp phase_command(%{engineering: true, mode: mode, run: %{phase: :review}, image: image, review: review}) do
    {:claude, :review, Repository.command(:review, image, review.verdict, mode)}
  end

  defp phase_command(%{mode: mode, run: %{phase: phase}, image: image, proposal: proposal}) when mode in @independent_modes do
    {provider, capability, _script} = Map.fetch!(@phase_specs, phase)
    {provider, capability, Repository.command(phase, image, proposal, mode)}
  end

  defp phase_command(%{mode: :codex, run: %{phase: phase}, image: image, proposal: proposal}) do
    {_provider, capability, _script} = Map.fetch!(@phase_specs, phase)
    {:codex, capability, Repository.command(phase, image, proposal, :codex)}
  end

  defp phase_command(%{run: %{phase: phase}, image: image}) do
    {provider, capability, script} = Map.fetch!(@phase_specs, phase)
    outcome = ~S(printf '%s\n' '{"version":1,"status":"succeeded"}')
    {provider, capability, %{image: image, argv: ["/bin/sh", "-ec", script <> "\n" <> outcome]}}
  end

  defp jira_description?(body, url) when is_binary(body),
    do: String.trim(body) in [url, "<#{url}>", "[#{url}](#{url})", "[#{url}](<#{url}>)"]

  defp jira_description?(_body, _url), do: false
  defp pilot_mode("project"), do: :project
  defp pilot_mode("codex"), do: :codex
  defp pilot_mode("multi_agent"), do: :multi_agent
  defp pilot_mode("api_demo"), do: :api_demo
  defp pilot_mode("engineering_api"), do: :api_demo
  defp pilot_mode("engineering_ui"), do: :ui_filter
  defp pilot_mode("engineering_scope"), do: :scope_fixture
  defp pilot_mode("queue"), do: :queue
  defp pilot_mode(_default), do: :fixture
  defp jira_url(mode), do: @jira_origin <> "/browse/" <> jira_key(mode)
  defp jira_key(:fixture), do: "PILOT-1"
  defp jira_key(:codex), do: "PILOT-2"
  defp jira_key(:multi_agent), do: "PILOT-3"
  defp jira_key(:api_demo), do: "PILOT-4"
  defp jira_key(:ui_filter), do: "PILOT-5"
  defp jira_key(:ui_sort), do: "PILOT-6"
  defp jira_key(:scope_fixture), do: "PILOT-7"
  defp criterion(:fixture), do: @criteria
  defp criterion(:api_demo), do: "inventory-availability-contract"
  defp criterion(mode) when mode in [:ui_filter, :ui_sort], do: "inventory-catalog-interaction"
  defp criterion(_repository_mode), do: "version-label-normalization"

  defp engineering_policy(%{mode: :project} = pilot), do: InternalProject.policy(pilot)
  defp engineering_policy(%{mode: mode}), do: fixture_engineering_policy(mode)

  defp fixture_engineering_policy(mode) do
    repository = fixture_repository(mode)

    rule = %{
      "id" => "fixture-regression",
      "guidance" => "The isolated repository's acceptance checks must pass on the candidate.",
      "paths" => [],
      "checks" => ["fixture-regression"]
    }

    EngineeringPolicy.select(%{"version" => "pilot-v1", "repositories" => %{repository => [rule]}}, repository)
  end

  defp fixture_repository(:fixture), do: "synthetic-linear-v1"
  defp fixture_repository(:codex), do: "personal-codex-v1"
  defp fixture_repository(:multi_agent), do: "personal-multi-agent-v1"
  defp fixture_repository(:scope_fixture), do: "synthetic-scope-v1"
  defp fixture_repository(:api_demo), do: "personal-api-demo-v1"
  defp fixture_repository(mode) when mode in [:ui_filter, :ui_sort], do: "personal-frontend-demo-v1"
  defp jira_requirements(:fixture), do: @requirements
  defp jira_requirements(:scope_fixture), do: "Correct inventory eligibility for affected stores. The desired behavior has not been specified."
  defp jira_requirements(repository_mode), do: Repository.requirements(repository_mode)

  defp configured_runners?("api_demo", {:ok, path}, :error), do: absolute?(path)
  defp configured_runners?("engineering_api", {:ok, path}, :error), do: absolute?(path)
  defp configured_runners?("engineering_ui", :error, {:ok, path}), do: absolute?(path)
  defp configured_runners?("engineering_scope", :error, :error), do: true
  defp configured_runners?("queue", {:ok, api}, {:ok, frontend}), do: absolute?(api) and absolute?(frontend)
  defp configured_runners?(mode, :error, :error), do: mode not in ["api_demo", "queue" | @engineering_modes]
  defp configured_runners?(_mode, _api, _frontend), do: false

  defp queue_since(_mode, nil), do: {:ok, nil}

  defp queue_since("queue", value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _offset} -> {:ok, date}
      _invalid -> :error
    end
  end

  defp queue_since(_mode, _value), do: :error

  defp inline_demos?("queue", %{"inline_demos" => true, "in_progress_state_id" => id}), do: uuid?(id)
  defp inline_demos?(_mode, settings), do: Map.get(settings, "inline_demos", false) == false

  defp optional_effects?(mode, settings) do
    inline_demos?(mode, settings) and publication_runner?(mode, Map.get(settings, "publication_runner")) and
      review_runner?(mode, settings) and readiness_runner?(mode, settings)
  end

  defp readiness_runner?(mode, %{"readiness_runner" => runner, "ready_for_test_state_id" => ready} = settings) do
    mode in ["engineering_api", "engineering_ui"] and absolute?(runner) and uuid?(ready) and
      absolute?(settings["review_runner"]) and absolute?(settings["publication_runner"]) and
      ready not in [settings["human_review_state_id"], settings["in_progress_state_id"]]
  end

  defp readiness_runner?(_mode, settings),
    do: not Map.has_key?(settings, "readiness_runner") and not Map.has_key?(settings, "ready_for_test_state_id")

  defp review_runner?(mode, %{"review_runner" => runner, "in_progress_state_id" => progress}),
    do: mode in ["engineering_api", "engineering_ui"] and absolute?(runner) and uuid?(progress)

  defp review_runner?(_mode, settings), do: not Map.has_key?(settings, "review_runner")

  defp publication_runner?(_mode, nil), do: true
  defp publication_runner?(mode, runner) when mode in ["recoverable_fixture", "engineering_api", "engineering_ui"], do: absolute?(runner)
  defp publication_runner?(_mode, _runner), do: false

  defp scoped_settings?("queue", settings), do: map_size(settings) == 4 and not Map.has_key?(settings, "issue_id")
  defp scoped_settings?(_mode, %{"issue_id" => issue} = settings), do: map_size(settings) == 5 and uuid?(issue)
  defp scoped_settings?(_mode, _settings), do: false

  defp progress_state?(mode, progress, review) when mode in @engineering_modes, do: uuid?(progress) and progress != review
  defp progress_state?(_mode, nil, _review), do: true
  defp progress_state?("queue", progress, review), do: uuid?(progress) and progress != review
  defp progress_state?(_mode, _progress, _review), do: false

  defp fetch_jira(link, mode) do
    key = jira_key(mode)
    endpoint = "/rest/api/3/issue/" <> key
    config = %{"base_url" => @jira_origin, "project_key" => "PILOT", "email" => "fixture@example.test", "api_token" => "fixture"}

    request = fn "GET", ^endpoint, _query, nil, _settings ->
      {:ok, %{status: 200, body: %{"key" => key, "fields" => %{"summary" => "Synthetic pilot", "description" => jira_requirements(mode)}}}}
    end

    Jira.fetch_linked_issue(link, config, request_fun: request)
  end

  defp hold_inactive(%{mode: :project}, :pilot_daemon_stopped), do: :pilot_daemon_stopped

  defp hold_inactive(pilot, reason) do
    scope = journal_scope(pilot)

    case InternalAdmission.lookup(pilot.journal, scope) do
      {:ok, %{run_id: run_id, generation: generation, status: :ready, lease: nil}} ->
        case InternalAdmission.hold(pilot.journal, scope, {run_id, generation}, :parked) do
          :ok -> reason
          {:error, _error} -> :pilot_journal_unavailable
        end

      {:ok, _other} ->
        reason

      {:error, _error} ->
        :pilot_journal_unavailable
    end
  end

  defp open_journal(directory, root, boot) do
    case InternalAdmission.open(directory, root, boot) do
      {:error, :journal_missing} -> InternalAdmission.initialize(directory, root, boot)
      result -> result
    end
  end

  defp pinned(config), do: {config.agent.internal_pilot, config.tracker, config.workspace, config.worker, config.agent.operator}
  defp journal_scope(pilot), do: {pilot.scope.tracker.project_slug, pilot.scope.issue_id}
  defp unique_id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  defp digest(value), do: Base.encode16(:crypto.hash(:sha256, value), case: :lower)
  defp start_state?(value), do: String.downcase(String.trim(value)) in @start_states
  defp absolute?(value), do: is_binary(value) and Path.type(value) == :absolute
  defp uuid?(value), do: is_binary(value) and Regex.match?(~r/\A[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\z/, value)

  defp allowed_endpoint?("https://api.linear.app/graphql"), do: true

  defp allowed_endpoint?(endpoint) when is_binary(endpoint) do
    match?(%URI{scheme: "http", host: "127.0.0.1", path: "/graphql", userinfo: nil, query: nil, fragment: nil}, URI.parse(endpoint))
  end

  defp allowed_endpoint?(_endpoint), do: false

  defp log(pilot, message), do: Logger.info("Internal pilot issue_id=#{pilot.scope.issue_id} #{message}")
end
