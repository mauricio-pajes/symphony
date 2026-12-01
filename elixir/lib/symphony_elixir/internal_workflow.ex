defmodule SymphonyElixir.InternalWorkflow do
  @moduledoc """
  Reduces a serial, opt-in run under the orchestrator's existing issue claim.

  The caller owns durable admission, workspace leases, permissions, and process
  draining. Only host-verified data may be supplied as verification. Provider
  results cannot approve evidence or request tracker mutations.
  """

  alias SymphonyElixir.EngineeringPolicy

  @worker_phases [:understanding, :investigation, :planning, :implementation, :validation, :review, :demo]
  @max_criteria 64
  @max_reference_bytes 1024

  @enforce_keys [:run_id, :issue_id, :project_id, :requirements_revision, :policy_revision]
  defstruct [
    :run_id,
    :issue_id,
    :project_id,
    :requirements_revision,
    :policy_revision,
    :active_attempt,
    :plan_ref,
    :artifact,
    :correction,
    :review_ref,
    :engineering_policy,
    :engineering_report,
    :owner_id,
    :source_revision,
    :understanding_ref,
    :investigation_ref,
    :demo_ref,
    :publication,
    :qa_ref,
    :qa_feedback,
    :review_feedback,
    phase: :planning,
    status: :ready,
    independent_review: false,
    retry_limit: 2,
    correction_limit: 1,
    generation: 0,
    retries: 0,
    corrections: 0,
    criteria: [],
    evidence: %{}
  ]

  @type worker_phase :: :understanding | :investigation | :planning | :implementation | :validation | :review | :demo
  @type phase :: worker_phase() | :human_review | :code_complete | :review_monitoring | :ready_for_test
  @type attempt_id :: {run_id :: String.t(), boot_id :: String.t(), generation :: pos_integer()}
  @type hold_reason ::
          :operator_pause
          | :tracker_inactive
          | :provider_blocked
          | :retry_budget_exhausted
          | :correction_budget_exhausted
          | :invalid_outcome
          | :unverified_phase
          | :engineering_checks_blocked
          | :human_review
          | :publication_pending
          | :review_monitoring
          | :review_changes_requested
          | :readiness_pending
          | :ready_for_test
  @type heads :: %{required(String.t()) => %{base: String.t(), head: String.t()}}
  @type artifact :: %{optional(:heads) => heads(), ref: String.t(), revision: String.t()}
  @type correction :: %{artifact: artifact(), findings_ref: String.t()}
  @type evidence :: %{optional(String.t()) => String.t()}
  @type handoff :: %{
          plan_ref: String.t() | nil,
          artifact: artifact() | nil,
          correction: correction() | nil,
          review_ref: String.t() | nil,
          understanding_ref: String.t() | nil,
          investigation_ref: String.t() | nil,
          demo_ref: String.t() | nil,
          engineering_report: EngineeringPolicy.report() | nil,
          criteria: [String.t()],
          open_criteria: [String.t()],
          evidence: evidence()
        }
  @type attempt :: %{
          id: attempt_id(),
          issue_id: String.t(),
          project_id: String.t(),
          phase: worker_phase(),
          requirements_revision: String.t(),
          policy_revision: String.t(),
          write_mode: :read_only | :workspace_write,
          handoff: handoff()
        }
  @type review_verdict :: {:approved, review_ref :: String.t()} | {:changes_requested, findings_ref :: String.t()}
  @type engineering_validation :: {:validation, String.t(), String.t(), evidence(), EngineeringPolicy.receipt()}
  @type verification ::
          {:understanding | :investigation, String.t(), String.t()}
          | {:planning, requirements_revision :: String.t(), plan_ref :: String.t(), [criterion_id :: String.t()]}
          | {:implementation, requirements_revision :: String.t(), artifact()}
          | {:validation, requirements_revision :: String.t(), artifact_revision :: String.t(), evidence()}
          | engineering_validation()
          | {:review, requirements_revision :: String.t(), artifact_revision :: String.t(), review_verdict()}
          | {:demo, requirements_revision :: String.t(), artifact_revision :: String.t(), String.t()}
  @type directive :: :dispatch | :retry | {:park, hold_reason()}
  @type t :: %__MODULE__{
          run_id: String.t(),
          issue_id: String.t(),
          project_id: String.t(),
          requirements_revision: String.t(),
          policy_revision: String.t(),
          active_attempt: attempt_id() | nil,
          plan_ref: String.t() | nil,
          artifact: artifact() | nil,
          correction: correction() | nil,
          review_ref: String.t() | nil,
          engineering_policy: EngineeringPolicy.t() | nil,
          engineering_report: EngineeringPolicy.report() | nil,
          owner_id: String.t() | nil,
          source_revision: String.t() | nil,
          understanding_ref: String.t() | nil,
          investigation_ref: String.t() | nil,
          demo_ref: String.t() | nil,
          publication: map() | nil,
          qa_ref: String.t() | nil,
          qa_feedback: map() | nil,
          review_feedback: map() | nil,
          phase: phase(),
          status: :ready | :running | {:parked, hold_reason()},
          independent_review: boolean(),
          retry_limit: non_neg_integer(),
          correction_limit: non_neg_integer(),
          generation: non_neg_integer(),
          retries: non_neg_integer(),
          corrections: non_neg_integer(),
          criteria: [String.t()],
          evidence: evidence()
        }

  @doc "Creates a run from trusted admission and policy fields."
  @spec new(map()) :: {:ok, t()} | {:error, :invalid_workflow}
  def new(attrs) do
    identity = Map.take(attrs, @enforce_keys)
    policy = Map.take(attrs, [:independent_review, :retry_limit, :correction_limit, :engineering_policy, :owner_id, :source_revision])

    with true <- map_size(identity) == length(@enforce_keys) and Enum.all?(Map.values(identity), &reference?/1),
         run = struct!(__MODULE__, Map.merge(identity, policy)),
         true <- is_boolean(run.independent_review) and budget?(run.retry_limit) and budget?(run.correction_limit),
         true <- engineering_policy?(run.engineering_policy, run.policy_revision),
         true <- lifecycle_policy?(run) do
      {:ok, %{run | phase: first_phase(run)}}
    else
      false -> {:error, :invalid_workflow}
    end
  end

  @doc "Reserves one attempt. Persist the reservation and verify the worker lease before launch."
  @spec start(t(), String.t()) :: {:ok, t(), attempt()} | {:error, :not_dispatchable | :invalid_boot_id}
  def start(%__MODULE__{status: :ready, phase: phase} = run, boot_id) when phase in @worker_phases do
    if reference?(boot_id) do
      run = if phase == :validation, do: %{run | engineering_report: nil}, else: run
      generation = run.generation + 1
      id = {run.run_id, boot_id, generation}

      attempt = %{
        id: id,
        issue_id: run.issue_id,
        project_id: run.project_id,
        phase: phase,
        requirements_revision: run.requirements_revision,
        policy_revision: run.policy_revision,
        write_mode: if(phase == :implementation, do: :workspace_write, else: :read_only),
        handoff: handoff(run)
      }

      {:ok, %{run | status: :running, active_attempt: id, generation: generation}, attempt}
    else
      {:error, :invalid_boot_id}
    end
  end

  def start(%__MODULE__{}, _boot_id), do: {:error, :not_dispatchable}

  @doc """
  Applies a versioned candidate outcome after the current worker tree has exited.

  Verification is supplied by the orchestrator's trusted verifier and uses the
  exact requirements and workspace revisions. A stale attempt has no effect.
  """
  @spec record(t(), attempt_id(), term(), verification() | nil) :: {:ok, t(), directive()} | {:error, :stale_attempt}
  def record(%__MODULE__{status: :running, active_attempt: id} = run, id, outcome, verification) do
    reduce_outcome(run, outcome, verification)
  end

  def record(%__MODULE__{}, _id, _outcome, _verification), do: {:error, :stale_attempt}

  @doc "Parks after tracker inactivation or an operator pause. Drain any active worker first."
  @spec park(t(), :operator_pause | :tracker_inactive) :: t()
  def park(%__MODULE__{status: {:parked, _}} = run, _reason), do: run
  def park(%__MODULE__{} = run, reason) when reason in [:operator_pause, :tracker_inactive], do: hold(run, reason)

  @doc "Resumes a held run after the orchestrator verifies operator authority and tracker eligibility."
  @spec resume(t(), %{requirements_revision: String.t(), workspace_revision: String.t() | nil}) ::
          {:ok, t()} | {:error, :not_parked | :invalid_revisions | :human_review_required}
  def resume(%__MODULE__{status: {:parked, _}} = run, %{requirements_revision: requirements, workspace_revision: workspace}) do
    if reference?(requirements) and (is_nil(workspace) or reference?(workspace)) do
      resume_at_revisions(run, requirements, workspace)
    else
      {:error, :invalid_revisions}
    end
  end

  def resume(%__MODULE__{status: {:parked, _}}, _revisions), do: {:error, :invalid_revisions}
  def resume(%__MODULE__{}, _revisions), do: {:error, :not_parked}

  @doc "Returns the accepted handoff and the criteria still waiting for evidence."
  @spec handoff(t()) :: handoff()
  def handoff(%__MODULE__{} = run) do
    %{
      plan_ref: run.plan_ref,
      artifact: run.artifact,
      correction: run.correction,
      review_ref: run.review_ref,
      understanding_ref: run.understanding_ref,
      investigation_ref: run.investigation_ref,
      demo_ref: run.demo_ref,
      engineering_report: run.engineering_report,
      criteria: run.criteria,
      open_criteria: Enum.reject(run.criteria, &Map.has_key?(run.evidence, &1)),
      evidence: run.evidence
    }
  end

  @doc "Binds a host engineering receipt to the active validation attempt."
  @spec engineering_binding(t()) :: EngineeringPolicy.binding() | nil
  def engineering_binding(
        %__MODULE__{
          phase: :validation,
          status: :running,
          active_attempt: attempt_id,
          artifact: %{revision: revision},
          engineering_policy: policy
        } = run
      )
      when not is_nil(policy) do
    {repository, policy_revision} = EngineeringPolicy.identity(policy)

    %{
      run_id: run.run_id,
      attempt_id: attempt_id,
      issue_id: run.issue_id,
      project_id: run.project_id,
      repository: repository,
      policy_revision: policy_revision,
      requirements_revision: run.requirements_revision,
      artifact_revision: revision
    }
  end

  def engineering_binding(%__MODULE__{}), do: nil

  @doc "Returns the exact package that the owner can approve after the demo."
  @spec review_binding(t()) :: map() | nil
  def review_binding(%__MODULE__{owner_id: owner, demo_ref: demo, artifact: %{revision: revision, heads: heads}} = run)
      when is_binary(owner) and is_binary(demo) do
    %{
      project_id: run.project_id,
      issue_id: run.issue_id,
      run_id: run.run_id,
      generation: run.generation,
      requirements_revision: run.requirements_revision,
      policy_revision: run.policy_revision,
      source_revision: run.source_revision,
      artifact_revision: revision,
      heads: heads,
      demo_ref: demo,
      review_ref: run.review_ref
    }
  end

  def review_binding(%__MODULE__{}), do: nil

  @doc "Stages an owner-approved publication intent. The host authenticates the actor and observes the current package."
  @spec approve_review(t(), map(), map()) :: {:ok, t()} | {:error, :invalid_review_approval}
  def approve_review(
        %__MODULE__{phase: :human_review, status: {:parked, :human_review}, owner_id: owner, qa_feedback: nil} = run,
        %{actor: owner, binding: binding, ref: ref},
        binding
      )
      when is_binary(owner) and is_map(binding) do
    if binding == review_binding(run) and reference?(ref) do
      id = :crypto.hash(:sha256, Jason.encode!([run.run_id, run.generation, ref])) |> Base.encode16(case: :lower)
      pending = %{id: id, actor: owner, approval_ref: ref, binding: binding}
      {:ok, hold(%{run | phase: :code_complete, publication: pending}, :publication_pending)}
    else
      {:error, :invalid_review_approval}
    end
  end

  def approve_review(%__MODULE__{}, _approval, _observed), do: {:error, :invalid_review_approval}

  @doc "Records one immutable QA report for the authenticated owner and reviewed package."
  @spec record_qa_feedback(t(), map()) :: {:ok, t()} | {:error, :invalid_qa_feedback}
  def record_qa_feedback(%__MODULE__{} = run, %{actor: actor, binding: binding, text: text} = feedback) do
    with true <- run.phase in [:human_review, :code_complete, :review_monitoring, :ready_for_test],
         true <- is_binary(actor) and actor == run.owner_id and is_map(binding),
         true <- binding == review_binding(run),
         true <- valid_feedback_text?(text),
         true <- is_nil(run.qa_feedback) or Map.take(run.qa_feedback, [:actor, :binding, :text]) == feedback do
      {:ok, %{run | qa_feedback: run.qa_feedback || feedback}}
    else
      false -> {:error, :invalid_qa_feedback}
    end
  end

  def record_qa_feedback(%__MODULE__{}, _feedback), do: {:error, :invalid_qa_feedback}

  @doc "Persists the QA handoff before the host projects In Progress."
  @spec prepare_qa_feedback(t(), map()) :: {:ok, t()} | {:error, :invalid_qa_feedback}
  def prepare_qa_feedback(%{qa_feedback: %{binding: binding} = feedback} = run, metadata) do
    keys = [:id, :findings_ref, :description_sha256]
    unchanged = not Map.has_key?(feedback, :id) or Map.take(feedback, keys) == metadata

    if binding == review_binding(run) and unchanged and Enum.all?(keys, &reference?(metadata[&1])) do
      {:ok, %{run | qa_feedback: Map.merge(feedback, Map.take(metadata, [:id, :findings_ref, :description_sha256]))}}
    else
      {:error, :invalid_qa_feedback}
    end
  end

  def prepare_qa_feedback(%__MODULE__{}, _metadata), do: {:error, :invalid_qa_feedback}

  @doc "Resumes one authenticated QA correction after its tracker effect is confirmed."
  @spec resume_qa_feedback(t(), String.t()) :: {:ok, t()} | {:error, :invalid_qa_feedback}
  def resume_qa_feedback(%{qa_feedback: %{id: id, findings_ref: ref, binding: binding} = report} = run, id)
      when run.phase in [:human_review, :code_complete, :review_monitoring, :ready_for_test] do
    if binding == review_binding(run) do
      feedback = run.review_feedback || %{history: [], pending: nil, reworking: false}
      events = if feedback.pending, do: feedback.pending.events, else: []
      feedback = %{feedback | pending: nil, history: feedback.history ++ events, reworking: true}
      origin = %{actor: report.actor, report_id: id, kind: "operator_qa"}
      origin = if events == [], do: origin, else: Map.put(origin, :review_event_ids, events)
      correction = %{artifact: run.artifact, findings_ref: ref, provenance: origin}
      {:ok, reset_correction(run, correction, feedback)}
    else
      {:error, :invalid_qa_feedback}
    end
  end

  def resume_qa_feedback(%__MODULE__{}, _id), do: {:error, :invalid_qa_feedback}

  defp valid_feedback_text?(text) do
    is_binary(text) and byte_size(text) in 1..4096 and String.valid?(text) and String.trim(text) != ""
  end

  @doc "Confirms published review targets and the QA list after authoritative readback."
  @spec observe_publication(t(), map()) :: {:ok, t()} | {:error, :invalid_publication_observation}
  def observe_publication(
        %__MODULE__{phase: :code_complete, publication: %{id: id, binding: binding}, qa_feedback: nil} = run,
        %{id: id, binding: binding, review_refs: refs, qa_ref: qa_ref}
      ) do
    if reference?(qa_ref) and verified_criteria?(Map.keys(binding.heads), refs) do
      publication = Map.put(run.publication, :review_refs, refs)
      {:ok, hold(%{run | phase: :review_monitoring, publication: publication, qa_ref: qa_ref}, :review_monitoring)}
    else
      {:error, :invalid_publication_observation}
    end
  end

  def observe_publication(%__MODULE__{}, _observed), do: {:error, :invalid_publication_observation}

  @doc "Stages exact-head review findings before any tracker effect."
  @spec stage_review_feedback(t(), map()) :: {:ok, t()} | {:error, :invalid_review_feedback}
  def stage_review_feedback(%{phase: :review_monitoring, qa_feedback: nil, publication: %{binding: binding}} = run, feedback) do
    history = if run.review_feedback, do: run.review_feedback.history, else: []

    with %{id: id, binding: ^binding, findings_ref: ref, events: events, labels: labels} <- feedback,
         true <- reference?(id) and reference?(ref),
         true <- is_list(events) and length(events) in 1..32 and Enum.all?(events, &reference?/1),
         true <- events == Enum.uniq(events) and Enum.all?(events, &(&1 not in history)),
         true <- is_list(labels) and labels != [] and Enum.all?(labels, &(&1 in ["ai", "human"])),
         true <- length(history ++ events) <= 64 do
      stored = %{pending: feedback, history: history, reworking: false}
      {:ok, hold(%{run | review_feedback: stored}, :review_changes_requested)}
    else
      _unconfirmed -> {:error, :invalid_review_feedback}
    end
  end

  def stage_review_feedback(%__MODULE__{}, _feedback), do: {:error, :invalid_review_feedback}

  @doc "Resumes the same run only after the host confirms the feedback projection."
  @spec resume_review_feedback(t(), String.t()) :: {:ok, t()} | {:error, :invalid_review_feedback}
  def resume_review_feedback(
        %{phase: :review_monitoring, status: {:parked, :review_changes_requested}, review_feedback: feedback} = run,
        id
      ) do
    case feedback do
      %{pending: %{id: ^id} = pending, history: history} ->
        feedback = %{pending: nil, history: history ++ pending.events, reworking: true}
        correction = %{artifact: run.artifact, findings_ref: pending.findings_ref}

        {:ok, reset_correction(run, correction, feedback)}

      _unconfirmed ->
        {:error, :invalid_review_feedback}
    end
  end

  def resume_review_feedback(%__MODULE__{}, _id), do: {:error, :invalid_review_feedback}

  defp reset_correction(run, correction, feedback) do
    %{
      run
      | phase: :implementation,
        status: :ready,
        correction: correction,
        review_feedback: feedback,
        publication: nil,
        qa_ref: nil,
        qa_feedback: nil,
        demo_ref: nil,
        artifact: nil,
        review_ref: nil,
        engineering_report: nil,
        evidence: %{},
        corrections: 0,
        retries: 0
    }
  end

  @doc "Stages a readiness intent before any tracker mutation."
  @spec stage_readiness(t(), map()) :: {:ok, t()} | {:error, :invalid_readiness_observation}
  def stage_readiness(%{phase: :review_monitoring, qa_feedback: nil, publication: publication} = run, proof) do
    with %{id: id, binding: binding, qa_ref: qa_ref, evidence_ref: ref, description_sha256: description} <- proof,
         true <- id == publication.id and binding == publication.binding and qa_ref == run.qa_ref,
         true <- reference?(ref) and reference?(description),
         true <- run.status in [{:parked, :review_monitoring}, {:parked, :readiness_pending}] do
      publication = Map.put(publication, :readiness, proof)
      {:ok, hold(%{run | publication: publication}, :readiness_pending)}
    else
      _unconfirmed -> {:error, :invalid_readiness_observation}
    end
  end

  def stage_readiness(%__MODULE__{}, _proof), do: {:error, :invalid_readiness_observation}

  @doc "Stages withdrawal when the observed readiness gates no longer hold."
  @spec withdraw_readiness(t()) :: {:ok, t()} | {:error, :invalid_readiness_observation}
  def withdraw_readiness(%{qa_feedback: nil, publication: %{readiness: proof} = publication} = run)
      when run.phase in [:review_monitoring, :ready_for_test] do
    publication = Map.put(publication, :readiness, Map.put(proof, :withdrawn, true))
    {:ok, hold(%{run | phase: :review_monitoring, publication: publication}, :readiness_pending)}
  end

  def withdraw_readiness(%__MODULE__{}), do: {:error, :invalid_readiness_observation}

  @doc "Completes a withdrawn readiness projection without authorizing a code change."
  @spec confirm_withdrawal(t()) :: {:ok, t()} | {:error, :invalid_readiness_observation}
  def confirm_withdrawal(%{phase: :review_monitoring, status: {:parked, :readiness_pending}, publication: %{readiness: %{withdrawn: true}} = publication} = run) do
    {:ok, hold(%{run | publication: Map.delete(publication, :readiness)}, :review_monitoring)}
  end

  def confirm_withdrawal(%__MODULE__{}), do: {:error, :invalid_readiness_observation}

  @doc "Records readiness only after the host verifies all four review and environment conditions."
  @spec observe_readiness(t(), map()) :: {:ok, t()} | {:error, :invalid_readiness_observation}
  def observe_readiness(
        %__MODULE__{phase: :review_monitoring, publication: %{id: id, binding: binding}, qa_feedback: nil} = run,
        %{id: id, binding: binding, approvals: true, checks: true, threads: true, environment: true}
      )
      when run.status in [{:parked, :review_monitoring}, {:parked, :readiness_pending}] do
    if get_in(run.publication, [:readiness, :withdrawn]) == true do
      {:error, :invalid_readiness_observation}
    else
      {:ok, hold(%{run | phase: :ready_for_test}, :ready_for_test)}
    end
  end

  def observe_readiness(%__MODULE__{}, _observed), do: {:error, :invalid_readiness_observation}

  defp reduce_outcome(run, %{version: 1, status: :succeeded}, verification), do: advance(run, verification)

  defp reduce_outcome(run, %{version: 1, status: :retryable}, _verification) do
    if run.retries < run.retry_limit do
      {:ok, %{run | status: :ready, active_attempt: nil, retries: run.retries + 1}, :retry}
    else
      parked(run, :retry_budget_exhausted)
    end
  end

  defp reduce_outcome(run, %{version: 1, status: :blocked}, _verification), do: parked(run, :provider_blocked)

  defp reduce_outcome(run, %{version: 1, status: :changes_requested}, verification),
    do: correct(run, verification)

  defp reduce_outcome(run, _outcome, _verification), do: parked(run, :invalid_outcome)

  defp advance(%{phase: :understanding, requirements_revision: req} = run, {:understanding, req, ref}) do
    if reference?(ref) do
      dispatch(%{run | understanding_ref: ref}, :investigation)
    else
      parked(run, :unverified_phase)
    end
  end

  defp advance(%{phase: :investigation, requirements_revision: req} = run, {:investigation, req, ref}) do
    if reference?(ref), do: dispatch(%{run | investigation_ref: ref}, :planning), else: parked(run, :unverified_phase)
  end

  defp advance(%{phase: :planning, requirements_revision: req} = run, {:planning, req, plan_ref, criteria}) do
    if reference?(plan_ref) and criteria?(criteria) do
      dispatch(%{run | plan_ref: plan_ref, criteria: criteria}, :implementation)
    else
      parked(run, :unverified_phase)
    end
  end

  defp advance(%{phase: :implementation, requirements_revision: req} = run, {:implementation, req, artifact}) do
    if valid_artifact?(run, artifact) do
      dispatch(%{run | artifact: Map.take(artifact, [:ref, :revision, :heads])}, :validation)
    else
      parked(run, :unverified_phase)
    end
  end

  defp advance(
         %{phase: :validation, requirements_revision: req, artifact: %{revision: work}, engineering_policy: nil} = run,
         {:validation, req, work, evidence}
       ),
       do: finish_validation(run, evidence)

  defp advance(
         %{phase: :validation, requirements_revision: req, artifact: %{revision: work}} = run,
         {:validation, req, work, evidence, receipt}
       )
       when not is_nil(run.engineering_policy) do
    case EngineeringPolicy.evaluate(run.engineering_policy, engineering_binding(run), receipt) do
      {:ok, report} -> finish_validation(%{run | engineering_report: report}, evidence)
      {:blocked, report} -> parked(%{run | engineering_report: report}, :engineering_checks_blocked)
      {:error, :invalid_engineering_receipt} -> parked(%{run | engineering_report: nil}, :unverified_phase)
    end
  end

  defp advance(
         %{phase: :review, requirements_revision: req, artifact: %{revision: work}} = run,
         {:review, req, work, {:approved, ref}}
       ) do
    if reference?(ref) do
      after_review(%{run | review_ref: ref})
    else
      parked(run, :unverified_phase)
    end
  end

  defp advance(%{phase: :demo, requirements_revision: req, artifact: %{revision: revision}} = run, {:demo, req, revision, ref}) do
    if reference?(ref) do
      parked(%{run | phase: :human_review, demo_ref: ref}, :human_review)
    else
      parked(run, :unverified_phase)
    end
  end

  defp advance(run, _verification), do: parked(run, :unverified_phase)

  defp finish_validation(run, evidence) do
    cond do
      not verified_criteria?(run.criteria, evidence) -> parked(run, :unverified_phase)
      run.independent_review -> dispatch(%{run | evidence: evidence}, :review)
      true -> parked(%{run | phase: :human_review, evidence: evidence}, :human_review)
    end
  end

  defp after_review(%{owner_id: nil} = run), do: parked(%{run | phase: :human_review}, :human_review)
  defp after_review(run), do: dispatch(run, :demo)

  defp correct(
         %{phase: :review, requirements_revision: req, artifact: %{revision: work} = artifact} = run,
         {:review, req, work, {:changes_requested, findings_ref}}
       ) do
    cond do
      not reference?(findings_ref) ->
        parked(run, :unverified_phase)

      run.corrections >= run.correction_limit ->
        parked(run, :correction_budget_exhausted)

      true ->
        correction = %{artifact: artifact, findings_ref: findings_ref}
        dispatch(clear_artifact(%{run | corrections: run.corrections + 1, correction: correction}), :implementation)
    end
  end

  defp correct(run, _verification), do: parked(run, :unverified_phase)

  defp resume_at_revisions(%{phase: phase}, _requirements, _workspace)
       when phase in [:code_complete, :review_monitoring, :ready_for_test],
       do: {:error, :human_review_required}

  defp resume_at_revisions(%{requirements_revision: previous} = run, requirements, _workspace) when previous != requirements do
    {:ok,
     %{
       run
       | requirements_revision: requirements,
         phase: first_phase(run),
         status: :ready,
         plan_ref: nil,
         understanding_ref: nil,
         investigation_ref: nil,
         demo_ref: nil,
         publication: nil,
         qa_ref: nil,
         qa_feedback: nil,
         review_feedback: nil,
         artifact: nil,
         correction: nil,
         review_ref: nil,
         engineering_report: nil,
         criteria: [],
         evidence: %{},
         retries: 0,
         corrections: 0
     }}
  end

  defp resume_at_revisions(%{artifact: %{}}, _requirements, nil), do: {:error, :invalid_revisions}

  defp resume_at_revisions(%{artifact: %{revision: previous}, owner_id: owner}, _requirements, workspace)
       when is_binary(owner) and previous != workspace,
       do: {:error, :invalid_revisions}

  defp resume_at_revisions(%{artifact: %{revision: previous}} = run, _requirements, workspace) when previous != workspace do
    {:ok, clear_artifact(%{run | phase: :implementation, status: :ready, retries: 0})}
  end

  defp resume_at_revisions(%{phase: :human_review}, _requirements, _workspace), do: {:error, :human_review_required}

  defp resume_at_revisions(run, _requirements, _workspace), do: {:ok, %{run | status: :ready}}

  defp dispatch(run, next), do: {:ok, %{run | phase: next, status: :ready, active_attempt: nil, retries: 0}, :dispatch}
  defp parked(run, reason), do: {:ok, hold(run, reason), {:park, reason}}
  defp hold(run, reason), do: %{run | status: {:parked, reason}, active_attempt: nil}
  defp clear_artifact(run), do: %{run | artifact: nil, review_ref: nil, engineering_report: nil, evidence: %{}}

  defp first_phase(%{owner_id: nil}), do: :planning
  defp first_phase(_run), do: :understanding

  defp lifecycle_policy?(%{owner_id: nil, source_revision: nil}), do: true

  defp lifecycle_policy?(%{owner_id: owner, source_revision: source, independent_review: true}),
    do: reference?(owner) and reference?(source)

  defp lifecycle_policy?(_run), do: false

  defp valid_artifact?(run, %{ref: ref, revision: revision} = artifact) do
    reference?(ref) and reference?(revision) and (is_nil(run.owner_id) or valid_heads?(Map.get(artifact, :heads)))
  end

  defp valid_artifact?(_run, _artifact), do: false

  defp valid_heads?(heads) when is_map(heads) and map_size(heads) in 1..16 do
    Enum.all?(heads, fn
      {repo, %{base: base, head: head} = entry} when map_size(entry) == 2 ->
        reference?(repo) and reference?(base) and reference?(head)

      _entry ->
        false
    end)
  end

  defp valid_heads?(_heads), do: false

  defp engineering_policy?(nil, _revision), do: true
  defp engineering_policy?(policy, revision), do: EngineeringPolicy.pinned?(policy, revision)

  defp criteria?(criteria) when is_list(criteria) and criteria != [] and length(criteria) <= @max_criteria do
    Enum.all?(criteria, &reference?/1) and Enum.uniq(criteria) == criteria
  end

  defp criteria?(_criteria), do: false

  defp verified_criteria?(criteria, evidence) when is_map(evidence) and map_size(evidence) == length(criteria) do
    Enum.all?(criteria, &reference?(Map.get(evidence, &1)))
  end

  defp verified_criteria?(_criteria, _evidence), do: false

  defp reference?(value) when is_binary(value) and byte_size(value) in 1..@max_reference_bytes, do: String.trim(value) != ""
  defp reference?(_value), do: false

  defp budget?(value), do: is_integer(value) and value >= 0
end
