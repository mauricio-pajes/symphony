defmodule SymphonyElixir.AssignedQACLI do
  @moduledoc "Private, on-demand entry point for planning another engineer's QA."

  import Bitwise, only: [band: 2]
  alias SymphonyElixir.{AssignedQA, Config, Workflow}

  @fields ~w(workspace runner enrollment scope source)
  @source_text ~w(ticket candidate deployed_build deployment_evidence original_demo demo_observations diff)
  @usage "Usage: symphony assigned-qa (check|prepare) WORKFLOW.md REQUEST.json"

  @spec run([String.t()]) :: {:ok, map()} | {:error, term()}
  def run([action, workflow, path]) when action in ["check", "prepare"] do
    with {:ok, request} <- private_request(Path.expand(path)),
         {:ok, context} <- context(request),
         :ok <- Workflow.set_workflow_file_path(Path.expand(workflow)),
         {:ok, _settings} <- Config.settings() do
      run_action(action, context)
    end
  end

  def run(_args), do: {:error, @usage}

  @doc "Prepares or reopens the private plan bound to a specific Linear QA card."
  @spec prepare_issue(Path.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def prepare_issue(workspace, jira) do
    with {:ok, request} <- private_request(Path.join(workspace, "request.json")),
         {:ok, %{workspace: ^workspace, source: %{"ticket" => ^jira}} = context} <- context(request),
         :ok <- ensure_plan(context) do
      case private_document(Path.join(workspace, "assigned-qa-plan.json")) do
        {:ok, %{"source_revision" => revision, "status" => "awaiting_recording"} = plan}
        when revision == context.source_revision ->
          {:ok, plan}

        _invalid ->
          {:error, :qa_plan_conflict}
      end
    else
      {:ok, _unbound} -> {:error, :qa_source_unbound}
      {:error, _reason} = error -> error
    end
  end

  defp ensure_plan(context) do
    case run_action("prepare", context) do
      {:ok, _plan} -> :ok
      {:error, :qa_plan_already_exists} -> :ok
      error -> error
    end
  end

  defp run_action("check", context) do
    with {:ok, decisions} <- AssignedQA.preflight(context) do
      roles = Enum.map(decisions, &%{phase: &1.phase, provider: &1.target.provider})
      {:ok, %{status: "profiles_available", roles: roles, source_revision: context.source_revision}}
    end
  end

  defp run_action("prepare", context) do
    path = Path.join(context.workspace, "assigned-qa-plan.json")
    lock = path <> ".lock"

    with :ok <- File.mkdir(lock) do
      try do
        with {:error, :enoent} <- File.lstat(path),
             {:ok, packet} <- AssignedQA.prepare(context),
             staging = Path.join(lock, "plan.json"),
             :ok <- File.write(staging, Jason.encode_to_iodata!(packet), [:exclusive, :sync]),
             :ok <- File.chmod(staging, 0o600),
             :ok <- File.rename(staging, path) do
          {:ok, %{status: packet.status, path: path, source_revision: packet.source_revision}}
        else
          {:ok, _existing} -> {:error, :qa_plan_already_exists}
          {:error, _reason} = error -> error
        end
      after
        File.rm_rf(lock)
      end
    end
  end

  defp private_request(path) do
    with {:ok, request} <- private_document(path),
         true <- Enum.sort(Map.keys(request)) == Enum.sort(@fields) do
      {:ok, request}
    else
      _invalid -> {:error, :invalid_private_qa_request}
    end
  end

  defp private_document(path) do
    with {:ok, uid} <- private_directory(Path.dirname(path)),
         {:ok, %File.Stat{type: :regular, uid: ^uid, links: 1, mode: mode, size: size}} <- File.lstat(path),
         true <- band(mode, 0o077) == 0 and size in 1..500_000,
         {:ok, raw} <- File.read(path),
         {:ok, request} when is_map(request) <- Jason.decode(raw) do
      {:ok, request}
    else
      _invalid -> {:error, :invalid_private_qa_request}
    end
  end

  defp context(%{"workspace" => workspace, "runner" => runner, "enrollment" => enrollment, "scope" => scope, "source" => source}) do
    with {:ok, _uid} <- private_directory(workspace),
         true <- trusted_runner?(runner),
         {:ok, scope} <- read_scope(scope),
         true <- valid_source?(source) do
      revision = :crypto.hash(:sha256, Jason.encode!(source)) |> Base.encode16(case: :lower)

      {:ok,
       %{
         workspace: workspace,
         runner: runner,
         enrollment: enrollment,
         scope: scope,
         source: source,
         source_revision: revision
       }}
    else
      _invalid -> {:error, :invalid_qa_context}
    end
  end

  defp private_directory(path) when is_binary(path) do
    with :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- File.lstat(path),
         true <- band(mode, 0o077) == 0 do
      {:ok, uid}
    else
      _invalid -> :error
    end
  end

  defp private_directory(_path), do: :error

  defp trusted_runner?(path) when is_binary(path) do
    with :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path) do
      band(mode, 0o111) != 0 and band(mode, 0o022) == 0
    else
      _invalid -> false
    end
  end

  defp trusted_runner?(_path), do: false

  defp read_scope(%{"project" => project, "repositories" => repositories, "data_class" => data_class})
       when is_binary(project) and is_list(repositories) and is_binary(data_class) do
    {:ok, %{project: project, repositories: repositories, data_class: data_class, workspace_policy: "isolated", access: :read}}
  end

  defp read_scope(_scope), do: :error

  defp valid_source?(source) when is_map(source) do
    source["environment"] in ["local", "test", "sandbox", "staging"] and
      Enum.all?(@source_text, &nonempty?(source[&1])) and
      is_list(source["criteria"]) and source["criteria"] != [] and Enum.all?(source["criteria"], &nonempty?/1)
  end

  defp valid_source?(_source), do: false
  defp nonempty?(value), do: is_binary(value) and String.trim(value) != ""
end
