defmodule SymphonyElixir.InternalReadiness do
  @moduledoc "Verifies readiness and reconciles its tracker effects through the trusted host adapter."

  alias SymphonyElixir.{InternalPublication, InternalReviewMonitor, InternalWorkflow}

  @spec observe(InternalWorkflow.t(), Path.t(), Path.t()) :: {:ok, map() | nil} | {:error, atom()}
  def observe(run, workspace, runner) do
    input = Map.put(InternalReviewMonitor.context(run), :qa_ref, run.qa_ref)

    with {:ok, snapshot} <- InternalPublication.invoke(workspace, runner, :observe_readiness, input) do
      select(run, snapshot)
    end
  end

  @spec select(InternalWorkflow.t(), map()) :: {:ok, map() | nil} | {:error, :readiness_unconfirmed}
  def select(%{publication: %{id: id, binding: binding, review_refs: refs}} = run, snapshot)
      when run.phase in [:review_monitoring, :ready_for_test] and is_binary(run.qa_ref) do
    targets = Jason.decode!(Jason.encode!(InternalReviewMonitor.context(run).targets))

    case snapshot do
      %{"complete" => true, "targets" => ^targets, "review_refs" => ^refs, "qa_ref" => qa} when qa == run.qa_ref ->
        if Enum.all?(~w(approvals checks threads environment), &(snapshot[&1] == true)) do
          {:ok, %{id: id, binding: binding, qa_ref: qa, observation: snapshot}}
        else
          {:ok, nil}
        end

      _unconfirmed ->
        {:error, :readiness_unconfirmed}
    end
  end

  def select(_run, _snapshot), do: {:error, :readiness_unconfirmed}

  @spec project(InternalWorkflow.t(), Path.t(), Path.t()) :: :ok | :drift | {:error, :readiness_unconfirmed}
  def project(%{publication: %{readiness: proof}} = run, workspace, runner) do
    with {:ok, %{} = _current} <- observe(run, workspace, runner),
         input = InternalReviewMonitor.context(run) |> Map.put(:qa_ref, run.qa_ref) |> Map.put(:readiness, proof),
         :ok <- project_state(workspace, runner, :project_ready, :observe_ready_projection, input, "ready_for_test"),
         {:ok, %{} = _current} <- observe(run, workspace, runner) do
      :ok
    else
      {:ok, nil} -> :drift
      _unconfirmed -> {:error, :readiness_unconfirmed}
    end
  end

  @spec project_qa(InternalWorkflow.t(), Path.t(), Path.t()) :: :ok | {:error, atom()}
  def project_qa(%{qa_feedback: feedback} = run, workspace, runner) do
    binding = feedback.binding
    targets = binding.heads |> Enum.sort() |> Enum.map(fn {repo, commits} -> Map.put(commits, :repository, repo) end)
    input = %{id: feedback.id, issue_id: run.issue_id, source_revision: run.source_revision, targets: targets, feedback: feedback}
    project_state(workspace, runner, :project_qa_changes, :observe_qa_projection, input, "in_progress")
  end

  @spec withdraw(InternalWorkflow.t(), Path.t(), Path.t()) :: :ok | {:error, atom()}
  def withdraw(%{publication: %{readiness: proof}} = run, workspace, runner) do
    input = InternalReviewMonitor.context(run) |> Map.put(:readiness, proof)
    project_state(workspace, runner, :withdraw_ready, :observe_withdrawal, input, "human_review")
  end

  defp project_state(workspace, runner, write, read, input, state) do
    _response = InternalPublication.invoke(workspace, runner, write, input)

    case InternalPublication.invoke(workspace, runner, read, input) do
      {:ok, %{"id" => id, "state" => ^state, "labels_verified" => true}} when id == input.id -> :ok
      _unconfirmed -> {:error, :readiness_unconfirmed}
    end
  end
end
