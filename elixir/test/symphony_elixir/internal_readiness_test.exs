defmodule SymphonyElixir.InternalReadinessTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{InternalReadiness, InternalReviewMonitor, InternalWorkflow}

  setup do
    attrs = %{
      run_id: "run",
      issue_id: "issue",
      project_id: "project",
      requirements_revision: "requirements",
      policy_revision: "policy",
      owner_id: "owner",
      source_revision: "source",
      independent_review: true
    }

    {:ok, run} = InternalWorkflow.new(attrs)
    heads = %{"example/store" => %{base: "base", head: "head"}}
    artifact = %{revision: "candidate", ref: "diff", heads: heads}
    run = %{run | artifact: artifact, phase: :review_monitoring, demo_ref: "demo", review_ref: "review", qa_ref: "qa"}
    binding = InternalWorkflow.review_binding(run)
    publication = %{id: "published", binding: binding, review_refs: %{"example/store" => "pr"}}
    %{run: %{run | status: {:parked, :review_monitoring}, publication: publication}}
  end

  test "requires every current gate and rejects partial or misbound observations", %{run: run} do
    snapshot = snapshot(run)
    assert {:ok, proof} = InternalReadiness.select(run, snapshot)
    assert proof.binding == run.publication.binding and proof.qa_ref == run.qa_ref

    for gate <- ~w(approvals checks threads environment) do
      assert {:ok, nil} = InternalReadiness.select(run, Map.put(snapshot, gate, false))
    end

    for key <- ~w(complete targets review_refs qa_ref) do
      assert {:error, :readiness_unconfirmed} = InternalReadiness.select(run, Map.put(snapshot, key, nil))
    end

    assert {:error, :readiness_unconfirmed} = InternalReadiness.select(%{run | publication: nil}, snapshot)
  end

  test "stages readiness and withdraws it without authorizing implementation", %{run: run} do
    {:ok, proof} = InternalReadiness.select(run, snapshot(run))
    proof = proof |> Map.delete(:observation) |> Map.merge(%{evidence_ref: "proof", description_sha256: "description"})
    assert {:ok, pending} = InternalWorkflow.stage_readiness(run, proof)
    assert pending.status == {:parked, :readiness_pending} and pending.phase == :review_monitoring
    assert {:error, :invalid_readiness_observation} = InternalWorkflow.stage_readiness(run, %{})
    invalid_phase = %{run | phase: :implementation}
    assert {:error, :invalid_readiness_observation} = InternalWorkflow.stage_readiness(invalid_phase, proof)
    assert {:error, :invalid_readiness_observation} = InternalWorkflow.withdraw_readiness(run)
    assert {:error, :invalid_readiness_observation} = InternalWorkflow.confirm_withdrawal(run)
    gates = %{id: proof.id, binding: proof.binding, approvals: true, checks: true, threads: true, environment: true}
    assert {:ok, ready} = InternalWorkflow.observe_readiness(pending, gates)
    assert {:ok, withdrawn} = InternalWorkflow.withdraw_readiness(ready)
    assert {:error, :invalid_readiness_observation} = InternalWorkflow.observe_readiness(withdrawn, gates)
    assert {:ok, monitoring} = InternalWorkflow.confirm_withdrawal(withdrawn)
    assert monitoring.status == {:parked, :review_monitoring}
    assert monitoring.artifact == run.artifact and monitoring.run_id == run.run_id
    refute Map.has_key?(monitoring.publication, :readiness)
  end

  test "QA metadata and provenance remain tied to the rejected package", %{run: run} do
    feedback = %{actor: "owner", binding: InternalWorkflow.review_binding(run), text: "Reproduce the empty response"}
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.prepare_qa_feedback(run, %{})
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.resume_qa_feedback(run, "report")
    {:ok, captured} = InternalWorkflow.record_qa_feedback(run, feedback)
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.prepare_qa_feedback(captured, %{})
    metadata = %{id: "report", findings_ref: "findings", description_sha256: "description"}
    assert {:ok, staged} = InternalWorkflow.prepare_qa_feedback(captured, metadata)
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.prepare_qa_feedback(staged, %{metadata | id: "other"})
    assert {:ok, ^staged} = InternalWorkflow.record_qa_feedback(staged, feedback)
    assert staged.status == run.status and staged.artifact == run.artifact
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.resume_qa_feedback(staged, "different")
    assert {:error, :invalid_qa_feedback} = InternalWorkflow.resume_qa_feedback(%{staged | generation: 20}, "report")
    assert {:ok, correction} = InternalWorkflow.resume_qa_feedback(staged, "report")
    assert correction.phase == :implementation and correction.status == :ready
    assert correction.qa_feedback == nil and correction.demo_ref == nil and correction.publication == nil
    assert correction.correction.provenance == %{actor: "owner", report_id: "report", kind: "operator_qa"}
    assert correction.correction.artifact == run.artifact
    pending = %{events: ["review-event"], summary: "Additional finding"}
    feedback = %{history: [], pending: pending, reworking: false}
    assert {:ok, merged} = InternalWorkflow.resume_qa_feedback(%{staged | review_feedback: feedback}, "report")
    assert merged.review_feedback.history == ["review-event"]
    assert merged.correction.provenance.review_event_ids == ["review-event"]
  end

  defp snapshot(run) do
    %{
      "complete" => true,
      "targets" => Jason.decode!(Jason.encode!(InternalReviewMonitor.context(run).targets)),
      "review_refs" => run.publication.review_refs,
      "qa_ref" => run.qa_ref,
      "approvals" => true,
      "checks" => true,
      "threads" => true,
      "environment" => true
    }
  end
end
