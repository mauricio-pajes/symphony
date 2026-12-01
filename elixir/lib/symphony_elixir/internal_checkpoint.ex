defmodule SymphonyElixir.InternalCheckpoint do
  @moduledoc """
  Encodes trusted reducer state for atomic storage with admission and leases.

  Recovery takes fresh host observations. A drained but interrupted attempt
  is not a committed phase. Its generation will differ from the checkpoint.
  """
  alias SymphonyElixir.{EngineeringPolicy, InternalAdmission, InternalWorkflow}

  @version 1
  @max_bytes 49_152

  @type observation :: %{
          workspace_id: String.t(),
          source_revision: String.t(),
          owner_id: String.t(),
          requirements_revision: String.t(),
          policy_revision: String.t(),
          artifact: InternalWorkflow.artifact() | nil
        }
  @type review_event :: {:review_feedback, map()} | {:resume_review_feedback, String.t()}
  @type publication_event :: {:approve, map(), map()} | {:published, map()} | {:ready_for_test, map()}
  @type qa_event :: {:qa, map()} | {:prepare_qa, map()} | {:resume_qa, String.t()}
  @type readiness_event :: {:stage_readiness, map()} | :withdraw_readiness | :confirm_withdrawal
  @type event :: publication_event() | qa_event() | review_event() | readiness_event()

  @doc "Encodes inactive recoverable runs. Earlier workflows keep their existing journal records."
  @spec encode(InternalWorkflow.t()) :: {:ok, String.t() | nil} | {:error, :invalid_checkpoint}
  def encode(%InternalWorkflow{owner_id: nil}), do: {:ok, nil}

  def encode(%InternalWorkflow{active_attempt: nil, status: status} = run) when status != :running do
    bytes = :erlang.term_to_binary({@version, run})
    if byte_size(bytes) <= @max_bytes, do: {:ok, Base.encode64(bytes)}, else: {:error, :invalid_checkpoint}
  end

  def encode(%InternalWorkflow{}), do: {:error, :invalid_checkpoint}

  @doc "Restores a committed phase only when identity, authority and the candidate still match."
  @spec restore(InternalAdmission.record(), observation()) :: {:ok, InternalWorkflow.t()} | {:error, :checkpoint_unconfirmed}
  def restore(%{lease: nil, checkpoint: checkpoint} = record, observed) do
    with {:ok, run} <- decode(checkpoint),
         true <- same_record?(record, run),
         true <- observed == observed_binding(record.workspace_id, run) do
      {:ok, run}
    else
      _unconfirmed -> {:error, :checkpoint_unconfirmed}
    end
  end

  def restore(_record, _observed), do: {:error, :checkpoint_unconfirmed}

  @doc "Persists an authenticated post-review event against the currently observed candidate."
  @spec transition(InternalAdmission.t(), InternalAdmission.scope(), observation(), event()) ::
          {:ok, InternalWorkflow.t()} | {:error, term()}
  def transition(journal, scope, observed, event) do
    with {:ok, %{status: :human_review, checkpoint: previous} = record} <- InternalAdmission.lookup(journal, scope),
         {:ok, run} <- restore(record, observed),
         {:ok, next} <- apply_event(run, event),
         {:ok, next_checkpoint} when is_binary(next_checkpoint) <- encode(next),
         binding = {run.run_id, run.generation},
         :ok <- persist_transition(journal, scope, binding, previous, next_checkpoint, next.status) do
      {:ok, next}
    else
      {:error, _reason} = error -> error
      _missing -> {:error, :checkpoint_unconfirmed}
    end
  end

  defp persist_transition(journal, scope, binding, previous, checkpoint, :ready),
    do: InternalAdmission.reopen_review(journal, scope, binding, previous, checkpoint)

  defp persist_transition(journal, scope, binding, previous, checkpoint, _status),
    do: InternalAdmission.replace_checkpoint(journal, scope, binding, previous, checkpoint)

  defp apply_event(run, {:approve, approval, binding}), do: InternalWorkflow.approve_review(run, approval, binding)
  defp apply_event(run, {:published, observation}), do: InternalWorkflow.observe_publication(run, observation)
  defp apply_event(run, {:ready_for_test, observation}), do: InternalWorkflow.observe_readiness(run, observation)
  defp apply_event(run, {:qa, feedback}), do: InternalWorkflow.record_qa_feedback(run, feedback)
  defp apply_event(run, {:prepare_qa, metadata}), do: InternalWorkflow.prepare_qa_feedback(run, metadata)
  defp apply_event(run, {:resume_qa, id}), do: InternalWorkflow.resume_qa_feedback(run, id)
  defp apply_event(run, {:stage_readiness, proof}), do: InternalWorkflow.stage_readiness(run, proof)
  defp apply_event(run, :withdraw_readiness), do: InternalWorkflow.withdraw_readiness(run)
  defp apply_event(run, :confirm_withdrawal), do: InternalWorkflow.confirm_withdrawal(run)
  defp apply_event(run, {:review_feedback, feedback}), do: InternalWorkflow.stage_review_feedback(run, feedback)
  defp apply_event(run, {:resume_review_feedback, id}), do: InternalWorkflow.resume_review_feedback(run, id)

  defp decode("{" <> _rest = envelope) do
    with {:ok, %{"kind" => "linear-inline-review-v1", "workflow_checkpoint" => checkpoint}} <- Jason.decode(envelope),
         true <- is_binary(checkpoint) and not String.starts_with?(checkpoint, "{") do
      decode(checkpoint)
    else
      _invalid -> :error
    end
  end

  defp decode(checkpoint) do
    Code.ensure_loaded!(InternalWorkflow)
    Code.ensure_loaded!(EngineeringPolicy)

    with {:ok, bytes} <- Base.decode64(checkpoint),
         <<131, tag, _rest::binary>> when tag != 80 and byte_size(bytes) <= @max_bytes <- bytes,
         {{@version, %InternalWorkflow{owner_id: owner, active_attempt: nil, status: status} = run}, size}
         when is_binary(owner) and status != :running and size == byte_size(bytes) <-
           :erlang.binary_to_term(bytes, [:safe, :used]) do
      {:ok, run |> Map.put_new(:qa_feedback, nil) |> Map.put_new(:review_feedback, nil)}
    else
      _invalid -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp same_record?(record, run) do
    {record.project_id, record.issue_id, record.run_id, record.generation} ==
      {run.project_id, run.issue_id, run.run_id, run.generation} and status_matches?(record.status, run)
  end

  defp status_matches?(:ready, %{status: :ready}), do: true

  defp status_matches?(:review_pending, %{phase: :human_review, status: {:parked, :human_review}}), do: true

  defp status_matches?(:human_review, %{phase: phase, status: {:parked, _reason}}),
    do: phase in [:human_review, :code_complete, :review_monitoring, :ready_for_test]

  defp status_matches?(:parked, %{status: {:parked, _reason}}), do: true
  defp status_matches?(_status, _run), do: false

  defp observed_binding(workspace_id, run) do
    %{
      workspace_id: workspace_id,
      source_revision: run.source_revision,
      owner_id: run.owner_id,
      requirements_revision: run.requirements_revision,
      policy_revision: run.policy_revision,
      artifact: run.artifact || (run.correction && run.correction.artifact)
    }
  end
end
