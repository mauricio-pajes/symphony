defmodule SymphonyElixir.InternalDispatch do
  @moduledoc """
  Binds verified container leases to routed internal phase attempts.

  One caller owns the admission journal and schedules each prepared lease
  once. The supervised worker only executes the attached lease. After the
  worker finishes or is stopped, the scheduler drains the container before
  verifying evidence or releasing the next phase. A failed mutation leaves
  the durable record in charge of redispatch.
  """

  alias SymphonyElixir.AgentProfiles
  alias SymphonyElixir.AgentRouter
  alias SymphonyElixir.AgentRouter.Request
  alias SymphonyElixir.EngineeringPolicy
  alias SymphonyElixir.InternalAdmission
  alias SymphonyElixir.InternalCheckpoint
  alias SymphonyElixir.InternalContainerWorker, as: Worker
  alias SymphonyElixir.InternalNativeChecks
  alias SymphonyElixir.InternalWorkflow

  @type routing :: %{
          optional(:native_validation) => %{registry: map(), changed_paths: [String.t()]},
          request: Request.t(),
          profiles: [AgentProfiles.Profile.t()],
          availability: AgentProfiles.Availability.t(),
          command_for: (AgentRouter.target() -> {:ok, Worker.command()} | {:error, term()})
        }

  @type prepared :: %{
          attempt: InternalWorkflow.attempt(),
          decision: AgentRouter.decision(),
          lease: Worker.lease(),
          native_checks: InternalNativeChecks.t() | nil
        }

  @type verifier :: (-> InternalWorkflow.verification() | nil)

  @doc "Routes the next phase and reserves a stopped worker for the selected execution target."
  @spec prepare(Worker.t(), InternalAdmission.t(), InternalWorkflow.t(), String.t(), Path.t(), routing()) ::
          {:ok, InternalWorkflow.t(), prepared()}
          | {:wait, AgentRouter.decision()}
          | {:blocked, AgentRouter.decision()}
          | {:error, term()}
  def prepare(worker, journal, workflow, boot_id, workspace, routing) do
    with {:ok, run, attempt} <- InternalWorkflow.start(workflow, boot_id),
         :ok <- engineering_scope(run.engineering_policy, routing.request),
         {:ok, workspace_id} <- Worker.workspace_id(worker, workspace),
         {:ok, request} <- request(routing.request, attempt, workspace_id),
         {:ok, decision} <- AgentRouter.route(request, routing.profiles, routing.availability),
         {:ok, command, native_checks} <- command(routing, run, decision.target),
         {:ok, lease} <- Worker.prepare(worker, journal, attempt, workspace, command) do
      {:ok, run, %{attempt: attempt, decision: decision, lease: lease, native_checks: native_checks}}
    end
  end

  @doc """
  Settles a bound attempt after confirming drain and running a trusted verifier.

  A stale or unbound result has no effect. The verifier inspects host evidence
  after the container can no longer write. The returned next phase is usable
  only after the journal has recorded the disposition.
  """
  @spec settle(Worker.t(), InternalAdmission.t(), InternalWorkflow.t(), prepared(), Worker.result(), verifier()) ::
          {:ok, InternalWorkflow.t(), InternalWorkflow.directive()} | {:error, term()}
  def settle(worker, journal, run, prepared, result, verify) do
    %{attempt: attempt, lease: lease} = prepared
    {lease_id, identity} = Worker.binding(lease)
    scope = {run.project_id, run.issue_id}

    with true <- run.active_attempt == attempt.id and attempt.id == lease_id,
         {:ok, ^identity} <- attached_identity(journal, scope, attempt.id),
         {:ok, candidate} <- Worker.outcome(lease, result),
         {:ok, proof} <- Worker.drain(worker, attempt.id, identity),
         verification = verification(candidate, verify, run, Map.get(prepared, :native_checks)),
         {:ok, next, directive} <- InternalWorkflow.record(run, attempt.id, candidate, verification),
         {:ok, checkpoint} <- InternalCheckpoint.encode(next),
         :ok <- InternalAdmission.finish(journal, scope, attempt.id, proof, disposition(directive), checkpoint) do
      {:ok, next, directive}
    else
      false -> {:error, :stale_attempt}
      {:ok, _identity} -> {:error, :stale_lease}
      error -> error
    end
  end

  @doc "Drains and parks a verified lease from the journal during cancellation or boot recovery."
  @spec recover(Worker.t(), InternalAdmission.t(), InternalAdmission.scope()) :: :ok | {:error, term()}
  def recover(worker, journal, scope) do
    with {:ok, %{run_id: run_id, lease: %{boot_id: boot_id, generation: generation, process_identity: identity}}} <-
           InternalAdmission.lookup(journal, scope),
         attempt_id = {run_id, boot_id, generation},
         {:ok, proof} <- recovery_proof(worker, attempt_id, identity) do
      InternalAdmission.finish(journal, scope, attempt_id, proof, :parked)
    else
      {:ok, _record} -> {:error, :no_lease}
      error -> error
    end
  end

  defp recovery_proof(worker, attempt_id, nil), do: Worker.drain_pending(worker, attempt_id)
  defp recovery_proof(worker, attempt_id, identity), do: Worker.drain(worker, attempt_id, identity)

  defp command(%{native_validation: %{registry: registry, changed_paths: paths}}, %{phase: :validation} = run, _target)
       when is_map(registry) do
    with policy when not is_nil(policy) <- run.engineering_policy,
         registry = with_candidate(registry, run.artifact),
         {:ok, native} <- InternalNativeChecks.prepare(policy, paths, registry) do
      {:ok, native.command, native}
    else
      _unavailable -> {:error, :invalid_native_checks}
    end
  end

  defp command(%{native_validation: _invalid}, %{phase: :validation}, _target), do: {:error, :invalid_native_checks}

  defp command(routing, _run, target) do
    with {:ok, command} <- routing.command_for.(target), do: {:ok, command, nil}
  end

  defp with_candidate(registry, artifact) do
    commits = get_in(artifact, [:heads, registry["repository"]])
    Map.put(registry, "candidate", %{artifact: artifact, commits: commits})
  end

  defp engineering_scope(nil, _request), do: :ok

  defp engineering_scope(policy, %Request{scope: %{repositories: [repository]}}) do
    case EngineeringPolicy.identity(policy) do
      {^repository, _revision} -> :ok
      _mismatch -> {:error, :engineering_repository_mismatch}
    end
  end

  defp engineering_scope(_policy, _request), do: {:error, :engineering_repository_mismatch}

  defp request(%Request{scope: %{project: project} = scope} = request, %{project_id: project} = attempt, workspace_id) do
    access = if attempt.write_mode == :workspace_write, do: :write, else: :read

    {:ok,
     %{
       request
       | run_id: elem(attempt.id, 0),
         phase: attempt.phase,
         requirements_revision: attempt.requirements_revision,
         policy_version: attempt.policy_revision,
         workspace_id: workspace_id,
         scope: Map.put(scope, :access, access)
     }}
  end

  defp request(_request, _attempt, _workspace_id), do: {:error, :routing_scope_mismatch}

  defp attached_identity(journal, scope, {run_id, boot_id, generation}) do
    with {:ok, %{run_id: ^run_id, lease: lease}} <- InternalAdmission.lookup(journal, scope),
         %{boot_id: ^boot_id, generation: ^generation, process_identity: identity} when is_binary(identity) <- lease do
      {:ok, identity}
    else
      {:error, reason} -> {:error, reason}
      _mismatch -> {:error, :stale_lease}
    end
  end

  defp verification(%{status: :succeeded}, verify, run, %{checks: _checks} = native) do
    with {:validation, requirements, revision, evidence} <- verify.(),
         binding when not is_nil(binding) <- InternalWorkflow.engineering_binding(run) do
      {:validation, requirements, revision, evidence, InternalNativeChecks.receipt(native, binding)}
    else
      _unverified -> nil
    end
  end

  defp verification(%{status: status}, verify, _run, nil) when status in [:succeeded, :changes_requested], do: verify.()
  defp verification(_candidate, _verify, _run, _native), do: nil

  defp disposition({:park, :human_review}), do: :review_pending
  defp disposition({:park, _reason}), do: :parked
  defp disposition(_next), do: :ready
end
