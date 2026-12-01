defmodule SymphonyElixir.InternalCheckpointTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{InternalAdmission, InternalCheckpoint, InternalPilotEvidence, InternalWorkflow}

  @scope {"project", "issue"}
  @artifact %{ref: "diff", revision: "candidate", heads: %{"example/store" => %{base: "base-a", head: "head-a"}}}
  @identity %{
    run_id: "run",
    project_id: "project",
    issue_id: "issue",
    requirements_revision: "requirements",
    policy_revision: "policy",
    owner_id: "owner",
    source_revision: "source",
    independent_review: true
  }
  @outcome %{version: 1, status: :succeeded}

  @tag :tmp_dir
  test "preserves the recoverable run when staging an inline demo across restart", %{tmp_dir: tmp_dir} do
    {state, workspace, journal} = journal(tmp_dir)
    {:ok, run} = InternalWorkflow.new(@identity)
    {:ok, encoded} = InternalCheckpoint.encode(run)
    :ok = InternalAdmission.admit(journal, @scope, "run", "workspace", encoded)
    run = Enum.reduce(review_steps(), run, &commit(journal, &2, &1))
    {:ok, checkpoint} = InternalCheckpoint.encode(run)
    intent = Jason.encode!(%{kind: "linear-inline-review-v1", workflow_checkpoint: checkpoint})

    assert {:error, :stale_checkpoint} = InternalAdmission.stage_review(journal, @scope, {"run", 7}, intent)
    assert :ok = InternalAdmission.stage_checkpoint_review(journal, @scope, {"run", 7}, checkpoint, intent)
    assert :ok = InternalAdmission.stage_checkpoint_review(journal, @scope, {"run", 7}, checkpoint, intent)

    assert {:error, :stale_checkpoint} =
             InternalAdmission.stage_checkpoint_review(journal, @scope, {"other-run", 7}, checkpoint, intent)

    assert {:error, :invalid_checkpoint} =
             InternalAdmission.stage_checkpoint_review(journal, @scope, {"run", 7}, "different", intent)

    {:ok, restarted} = InternalAdmission.open(state, workspace, "inline-boot")
    {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert {:ok, ^run} = InternalCheckpoint.restore(record, observation(@artifact))
    empty = %{record | checkpoint: "{}"}
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(empty, observation(@artifact))
    nested = Jason.encode!(%{kind: "linear-inline-review-v1", workflow_checkpoint: intent})
    recursive = %{record | checkpoint: nested}
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(recursive, observation(@artifact))
    assert :ok = InternalAdmission.confirm_review(restarted, @scope, {"run", 7})
    {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert {:ok, ^run} = InternalCheckpoint.restore(record, observation(@artifact))
  end

  @tag :tmp_dir
  test "recovers staged readiness and an immutable QA report before reopening", %{tmp_dir: tmp_dir} do
    {state, workspace, journal} = journal(tmp_dir)
    {:ok, run} = InternalWorkflow.new(@identity)
    {:ok, encoded} = InternalCheckpoint.encode(run)
    :ok = InternalAdmission.admit(journal, @scope, "run", "workspace", encoded)
    run = Enum.reduce(review_steps(), run, &commit(journal, &2, &1))
    :ok = InternalAdmission.confirm_review(journal, @scope, {"run", 7})
    binding = InternalWorkflow.review_binding(run)
    observed = observation(@artifact)
    approval = %{actor: "owner", ref: "approval", binding: binding}
    {:ok, approved} = InternalCheckpoint.transition(journal, @scope, observed, {:approve, approval, binding})
    publication = %{id: approved.publication.id, binding: binding, review_refs: %{"example/store" => "pr"}, qa_ref: "qa"}
    {:ok, _monitoring} = InternalCheckpoint.transition(journal, @scope, observed, {:published, publication})
    proof = %{id: publication.id, binding: binding, qa_ref: "qa", evidence_ref: "proof", description_sha256: "description"}
    assert {:ok, pending} = InternalCheckpoint.transition(journal, @scope, observed, {:stage_readiness, proof})
    {:ok, restarted} = InternalAdmission.open(state, workspace, "ready-boot")
    {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert {:ok, ^pending} = InternalCheckpoint.restore(record, observed)
    gates = %{id: publication.id, binding: binding, approvals: true, checks: true, threads: true, environment: true}
    assert {:ok, _ready} = InternalCheckpoint.transition(restarted, @scope, observed, {:ready_for_test, gates})
    assert {:ok, _withdrawn} = InternalCheckpoint.transition(restarted, @scope, observed, :withdraw_readiness)
    assert {:ok, _monitoring} = InternalCheckpoint.transition(restarted, @scope, observed, :confirm_withdrawal)
    assert {:ok, _pending} = InternalCheckpoint.transition(restarted, @scope, observed, {:stage_readiness, proof})
    assert {:ok, _ready} = InternalCheckpoint.transition(restarted, @scope, observed, {:ready_for_test, gates})
    report = %{actor: "owner", binding: binding, text: "Reproduce the empty response"}
    assert {:ok, _captured} = InternalCheckpoint.transition(restarted, @scope, observed, {:qa, report})
    metadata = %{id: "report", findings_ref: "findings", description_sha256: "description"}
    assert {:ok, staged} = InternalCheckpoint.transition(restarted, @scope, observed, {:prepare_qa, metadata})
    {:ok, restarted} = InternalAdmission.open(state, workspace, "qa-boot")
    {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert record.status == :human_review
    assert {:ok, ^staged} = InternalCheckpoint.restore(record, observed)
    assert {:ok, ready} = InternalCheckpoint.transition(restarted, @scope, observed, {:resume_qa, "report"})
    assert ready.correction.provenance.actor == "owner"
    assert {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert record.status == :ready and record.boot_id == "qa-boot"
    replay = InternalCheckpoint.transition(restarted, @scope, observed, {:resume_qa, "report"})
    assert replay == {:error, :checkpoint_unconfirmed}
  end

  @tag :tmp_dir
  test "recovers pending review findings and atomically reopens one implementation", %{tmp_dir: tmp_dir} do
    {state, workspace, journal} = journal(tmp_dir)
    {:ok, run} = InternalWorkflow.new(@identity)
    {:ok, encoded} = InternalCheckpoint.encode(run)
    assert :ok = InternalAdmission.admit(journal, @scope, "run", "workspace", encoded)
    run = Enum.reduce(review_steps(), run, &commit(journal, &2, &1))
    assert :ok = InternalAdmission.confirm_review(journal, @scope, {"run", 7})
    binding = InternalWorkflow.review_binding(run)
    observed = observation(@artifact)
    approval = %{actor: "owner", ref: "approval", binding: binding}
    {:ok, approved} = InternalCheckpoint.transition(journal, @scope, observed, {:approve, approval, binding})
    publication = %{id: approved.publication.id, binding: binding, review_refs: %{"example/store" => "pr"}, qa_ref: "qa"}
    {:ok, _monitoring} = InternalCheckpoint.transition(journal, @scope, observed, {:published, publication})
    feedback = %{id: "feedback", binding: binding, findings_ref: "findings", events: ["event"], labels: ["human"]}
    {:ok, _pending} = InternalCheckpoint.transition(journal, @scope, observed, {:review_feedback, feedback})
    {:ok, restarted} = InternalAdmission.open(state, workspace, "next-boot")
    assert {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert {:ok, pending} = InternalCheckpoint.restore(record, observed)
    assert pending.status == {:parked, :review_changes_requested}
    assert {:error, :invalid_checkpoint} = InternalAdmission.reopen_review(restarted, @scope, {"run", 7}, "", nil)
    assert {:error, :stale_checkpoint} = InternalAdmission.reopen_review(restarted, @scope, {"run", 8}, "", encoded)
    event = {:resume_review_feedback, "feedback"}
    assert {:ok, ready} = InternalCheckpoint.transition(restarted, @scope, observed, event)
    assert ready.phase == :implementation and ready.correction.findings_ref == "findings"
    assert {:ok, record} = InternalAdmission.lookup(restarted, @scope)
    assert record.status == :ready and record.boot_id == "next-boot"
    assert {:ok, ^ready} = InternalCheckpoint.restore(record, observed)
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.transition(restarted, @scope, observed, event)
    assert {:error, :stale_checkpoint} = InternalAdmission.reopen_review(restarted, @scope, {"run", 7}, "", encoded)
  end

  @tag :tmp_dir
  test "rejects malformed and misbound phase evidence before restoring it", %{tmp_dir: directory} do
    {:ok, run} = InternalWorkflow.new(@identity)
    invalid = %{summary: "Missing digest"}
    assert {:error, :pilot_evidence_unconfirmed} = InternalPilotEvidence.put(directory, run, :plan, invalid)
    plan = %{summary: "Use the registered requirements", revision: "digest"}
    assert {:ok, ref} = InternalPilotEvidence.put(directory, run, :plan, plan)
    assert {:ok, %{plan: ^plan}} = InternalPilotEvidence.handoffs(directory, %{run | plan_ref: ref})
    assert {:error, :pilot_evidence_unconfirmed} = InternalPilotEvidence.handoffs(directory, %{run | review_ref: ref})
  end

  @tag :tmp_dir
  test "commits each handoff with the lease and restores publication intent across boots", %{tmp_dir: tmp_dir} do
    {state, workspace, journal} = journal(tmp_dir)
    artifact = put_in(@artifact.heads["example/web"], %{base: "base-b", head: "head-b"})
    {:ok, run} = InternalWorkflow.new(@identity)
    {:ok, checkpoint} = InternalCheckpoint.encode(run)
    assert :ok = InternalAdmission.admit(journal, @scope, run.run_id, "workspace", checkpoint)

    run = commit(journal, run, {:understanding, "requirements", "walkthrough"})
    run = commit(journal, run, {:investigation, "requirements", "sources"})
    assert :ok = InternalAdmission.resume(journal, @scope, {"run", 2})
    assert {:ok, record} = InternalAdmission.lookup(journal, @scope)
    assert {:ok, restored} = InternalCheckpoint.restore(record, observation(nil))
    assert restored.phase == :planning
    assert %{understanding_ref: "walkthrough", investigation_ref: "sources"} = InternalWorkflow.handoff(restored)

    run = commit(journal, run, {:planning, "requirements", "plan", ["criterion"]})
    run = commit(journal, run, {:implementation, "requirements", artifact})
    run = commit(journal, run, {:validation, "requirements", "candidate", %{"criterion" => "test evidence"}})
    run = commit(journal, run, {:review, "requirements", "candidate", {:approved, "independent-review"}})
    assert run.phase == :demo
    assert InternalWorkflow.review_binding(run) == nil
    assert {:parked, :unverified_phase} = settle(run, {:demo, "requirements", "candidate", ""}).status
    run = commit(journal, run, {:demo, "requirements", "candidate", "demo"})
    binding = InternalWorkflow.review_binding(run)
    assert binding.generation == 7 and binding.heads == artifact.heads
    assert {:ok, record} = InternalAdmission.lookup(journal, @scope)
    assert record.status == :review_pending
    assert {:ok, ^run} = InternalCheckpoint.restore(record, observation(artifact))
    assert :ok = InternalAdmission.confirm_review(journal, @scope, {"run", 7})

    approval = %{actor: "owner", ref: "decision", binding: binding}
    event = {:approve, approval, binding}
    observed = observation(artifact)
    stale_artifact = put_in(artifact.heads["example/web"].head, "amended")
    stale_observation = observation(stale_artifact)
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.transition(journal, @scope, stale_observation, event)
    assert {:ok, approved} = InternalCheckpoint.transition(journal, @scope, observed, event)
    assert approved.phase == :code_complete

    assert {:ok, reopened} = InternalAdmission.open(state, workspace, "next-boot")
    assert {:ok, record} = InternalAdmission.lookup(reopened, @scope)
    assert {:ok, ^approved} = InternalCheckpoint.restore(record, observed)
    assert {:error, :invalid_review_approval} = InternalCheckpoint.transition(reopened, @scope, observed, event)
    assert {:error, :human_review_required} = InternalAdmission.resume(reopened, @scope, {"run", 7})
    stale = InternalAdmission.replace_checkpoint(reopened, @scope, {"run", 7}, checkpoint, checkpoint)
    assert stale == {:error, :stale_checkpoint}

    publication = %{
      id: approved.publication.id,
      binding: binding,
      review_refs: %{"example/store" => "pr-api", "example/web" => "pr-web"},
      qa_ref: "qa-list"
    }

    incomplete = %{publication | review_refs: Map.delete(publication.review_refs, "example/web")}

    assert {:error, :invalid_publication_observation} =
             InternalCheckpoint.transition(reopened, @scope, observed, {:published, incomplete})

    assert {:ok, monitoring} = InternalCheckpoint.transition(reopened, @scope, observed, {:published, publication})
    assert monitoring.phase == :review_monitoring
    readiness = %{id: publication.id, binding: binding, approvals: true, checks: true, threads: true, environment: true}
    assert {:ok, ready} = InternalCheckpoint.transition(reopened, @scope, observed, {:ready_for_test, readiness})
    assert ready.phase == :ready_for_test
    feedback = %{actor: "owner", binding: binding, text: "Observe QA retry"}
    assert {:ok, ready} = InternalCheckpoint.transition(reopened, @scope, observed, {:qa, feedback})
    assert ready.qa_feedback == feedback
    assert {:ok, record} = InternalAdmission.lookup(reopened, @scope)
    assert {:ok, ^ready} = InternalCheckpoint.restore(record, observed)
  end

  test "accepts one current QA report and requires reconciliation before approval" do
    run = review_ready()
    binding = InternalWorkflow.review_binding(run)
    feedback = %{actor: "owner", binding: binding, text: "Exercise rollback"}
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.record_qa_feedback(run, %{})
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.record_qa_feedback(run, %{feedback | actor: "agent"})
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.record_qa_feedback(run, %{feedback | text: " "})
    assert {:ok, held} = InternalWorkflow.record_qa_feedback(run, feedback)
    assert {:ok, ^held} = InternalWorkflow.record_qa_feedback(held, feedback)
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.record_qa_feedback(held, %{feedback | text: "Other result"})
    approval = %{actor: "owner", binding: binding, ref: "decision"}
    assert {:error, :invalid_review_approval} = InternalWorkflow.approve_review(held, approval, binding)
  end

  test "enforces actor, package, publication, approvals and readiness independently" do
    run = review_ready()
    binding = InternalWorkflow.review_binding(run)
    approval = %{actor: "owner", binding: binding, ref: "decision"}
    assert {:error, :invalid_review_approval} = InternalWorkflow.approve_review(run, %{approval | actor: "provider"}, binding)
    stale = %{binding | generation: binding.generation - 1}
    denied = InternalWorkflow.approve_review(run, %{approval | binding: stale}, stale)
    assert denied == {:error, :invalid_review_approval}
    assert {:error, :invalid_review_approval} = InternalWorkflow.approve_review(run, %{approval | ref: ""}, binding)
    assert {:error, :invalid_review_approval} = InternalWorkflow.approve_review(run, approval, %{binding | heads: %{}})
    assert {:ok, approved} = InternalWorkflow.approve_review(run, approval, binding)
    changed = %{requirements_revision: "new-requirements", workspace_revision: "new"}
    assert {:error, :human_review_required} = InternalWorkflow.resume(approved, changed)
    publication = %{id: approved.publication.id, binding: binding, review_refs: %{"example/store" => "pr"}, qa_ref: "qa"}
    invalid = {:error, :invalid_publication_observation}
    assert InternalWorkflow.observe_publication(approved, %{publication | review_refs: %{}}) == invalid
    assert InternalWorkflow.observe_publication(approved, %{publication | id: "different"}) == invalid
    assert {:ok, monitoring} = InternalWorkflow.observe_publication(approved, publication)

    evidence = %{id: publication.id, binding: binding, approvals: true, checks: true, threads: true, environment: true}

    for check <- [:approvals, :checks, :threads, :environment] do
      assert {:error, :invalid_readiness_observation} = InternalWorkflow.observe_readiness(monitoring, Map.put(evidence, check, false))
    end

    assert {:error, :invalid_revisions} = InternalWorkflow.resume(run, %{requirements_revision: "requirements", workspace_revision: "new"})

    assert {:error, :human_review_required} =
             InternalWorkflow.resume(run, %{requirements_revision: "requirements", workspace_revision: "candidate"})
  end

  @tag :tmp_dir
  test "blocks stale observations and interrupted attempts even after the container has drained", %{tmp_dir: tmp_dir} do
    {_, _, journal} = journal(tmp_dir)
    {:ok, run} = InternalWorkflow.new(@identity)
    {:ok, checkpoint} = InternalCheckpoint.encode(run)
    assert :ok = InternalAdmission.admit(journal, @scope, run.run_id, "workspace", checkpoint)
    assert {:ok, record} = InternalAdmission.lookup(journal, @scope)
    assert {:ok, ^run} = InternalCheckpoint.restore(record, observation(nil))

    observed = observation(nil)

    for key <- Map.keys(observed) do
      assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(record, Map.put(observed, key, "stale"))
    end

    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(%{record | checkpoint: "corrupt"}, observed)
    malformed = %{record | checkpoint: Base.encode64(<<131, 255>>)}
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(malformed, observed)
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(%{record | status: :completed}, observed)
    result = InternalCheckpoint.transition(journal, @scope, observed, {:published, %{}})
    assert result == {:error, :checkpoint_unconfirmed}
    assert {:error, :invalid_checkpoint} = InternalCheckpoint.encode(%{run | plan_ref: String.duplicate("x", 49_153)})

    {:ok, running, attempt} = InternalWorkflow.start(run, "boot")
    assert {:error, :invalid_checkpoint} = InternalCheckpoint.encode(running)
    assert :ok = InternalAdmission.reserve(journal, @scope, attempt.id)

    assert {:error, :invalid_checkpoint} =
             InternalAdmission.finish(journal, @scope, attempt.id, :process_tree_absence_verified, :parked, "")

    assert {:ok, record} = InternalAdmission.lookup(journal, @scope)
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(record, observed)
    assert :ok = InternalAdmission.finish(journal, @scope, attempt.id, :process_tree_absence_verified, :parked)
    assert {:ok, record} = InternalAdmission.lookup(journal, @scope)
    assert {:error, :checkpoint_unconfirmed} = InternalCheckpoint.restore(record, observed)
  end

  @tag :tmp_dir
  test "persists a committed block and refuses a malformed checkpoint field", %{tmp_dir: tmp_dir} do
    {state, _, journal} = journal(tmp_dir)
    {:ok, legacy} = InternalWorkflow.new(Map.drop(@identity, [:owner_id, :source_revision]))
    assert {:ok, nil} = InternalCheckpoint.encode(legacy)
    {:ok, run} = InternalWorkflow.new(@identity)
    assert {:ok, checkpoint} = InternalCheckpoint.encode(run)
    assert :ok = InternalAdmission.admit(journal, @scope, run.run_id, "workspace", checkpoint)
    next = commit(journal, run, {:understanding, "requirements", ""})
    assert {:ok, record} = InternalAdmission.lookup(journal, @scope)
    assert {:ok, ^next} = InternalCheckpoint.restore(record, observation(nil))
    invalid = InternalAdmission.replace_checkpoint(journal, @scope, {"run", 1}, checkpoint, "")
    assert invalid == {:error, :invalid_checkpoint}

    path = Path.join(state, "admission.json")
    ledger = File.read!(path) |> Jason.decode!()
    [entry] = ledger["records"]
    File.write!(path, Jason.encode!(%{ledger | "records" => [%{entry | "checkpoint" => 1}]}))
    assert {:error, :invalid_journal} = InternalAdmission.lookup(journal, @scope)
  end

  @tag :tmp_dir
  test "rejects journal growth before (rather than after) replacing the ledger", %{tmp_dir: tmp_dir} do
    {_, _, journal} = journal(tmp_dir)
    checkpoint = String.duplicate("a", 65_536)

    for n <- 1..15 do
      assert :ok = InternalAdmission.admit(journal, {"project", "issue-#{n}"}, "run-#{n}", "workspace-#{n}", checkpoint)
    end

    rejected = InternalAdmission.admit(journal, {"project", "issue-16"}, "run-16", "workspace-16", checkpoint)
    assert rejected == {:error, :journal_full}
    assert {:ok, records} = InternalAdmission.records(journal)
    assert map_size(records) == 15
  end

  test "rejects invalid life-cycle policy, missing handoffs and missing or malformed heads" do
    assert {:error, :invalid_workflow} = InternalWorkflow.new(%{@identity | independent_review: false})
    assert {:ok, run} = InternalWorkflow.new(@identity)
    assert {:parked, :unverified_phase} = settle(run, {:understanding, "requirements", ""}).status
    run = settle(run, {:understanding, "requirements", "u"})
    assert {:parked, :unverified_phase} = settle(run, {:investigation, "requirements", ""}).status
    run = settle(run, {:investigation, "requirements", "i"})
    run = settle(run, {:planning, "requirements", "plan", ["criterion"]})

    for artifact <- [nil, %{ref: "diff", revision: "candidate"}, %{@artifact | heads: %{"example" => %{head: "only"}}}] do
      assert {:parked, :unverified_phase} = settle(run, {:implementation, "requirements", artifact}).status
    end
  end

  defp review_ready do
    {:ok, run} = InternalWorkflow.new(@identity)
    Enum.reduce(review_steps(), run, fn verification, current -> settle(current, verification) end)
  end

  defp review_steps do
    [
      {:understanding, "requirements", "u"},
      {:investigation, "requirements", "i"},
      {:planning, "requirements", "plan", ["criterion"]},
      {:implementation, "requirements", @artifact},
      {:validation, "requirements", "candidate", %{"criterion" => "test"}},
      {:review, "requirements", "candidate", {:approved, "review"}},
      {:demo, "requirements", "candidate", "demo"}
    ]
  end

  defp settle(run, verification) do
    {:ok, running, attempt} = InternalWorkflow.start(run, "boot")
    {:ok, next, _directive} = InternalWorkflow.record(running, attempt.id, @outcome, verification)
    next
  end

  defp commit(journal, run, verification) do
    {:ok, running, attempt} = InternalWorkflow.start(run, "boot")
    assert :ok = InternalAdmission.reserve(journal, @scope, attempt.id)
    assert :ok = InternalAdmission.attach(journal, @scope, attempt.id, "container")
    {:ok, next, directive} = InternalWorkflow.record(running, attempt.id, @outcome, verification)
    {:ok, checkpoint} = InternalCheckpoint.encode(next)

    disposition =
      case directive do
        {:park, :human_review} -> :review_pending
        {:park, _reason} -> :parked
        _dispatch -> :ready
      end

    assert :ok = InternalAdmission.finish(journal, @scope, attempt.id, {:process_tree_drained, "container"}, disposition, checkpoint)
    next
  end

  defp journal(tmp_dir) do
    state = Path.join(tmp_dir, "state")
    workspace = Path.join(tmp_dir, "workspaces")
    File.mkdir!(state)
    File.chmod!(state, 0o700)
    File.mkdir!(workspace)
    {:ok, journal} = InternalAdmission.initialize(state, workspace, "boot")
    {state, workspace, journal}
  end

  defp observation(artifact) do
    %{
      workspace_id: "workspace",
      source_revision: "source",
      owner_id: "owner",
      requirements_revision: "requirements",
      policy_revision: "policy",
      artifact: artifact
    }
  end
end
