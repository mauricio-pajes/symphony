defmodule SymphonyElixir.InternalReviewMonitorTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{InternalReviewMonitor, InternalWorkflow}

  @heads %{"example/store" => %{base: "base", head: "head"}}
  @event %{
    "id" => "review-1",
    "kind" => "human",
    "repository" => "example/store",
    "head" => "head",
    "author" => "reviewer",
    "ref" => "https://github.com/example/store/pull/1#review-1",
    "updated_at" => "2026-11-30T12:00:00Z",
    "body" => "Handle the empty response."
  }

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
    artifact = %{revision: "candidate", ref: "diff", heads: @heads}
    run = %{run | artifact: artifact, phase: :review_monitoring, demo_ref: "demo", review_ref: "review"}
    run = %{run | status: {:parked, :review_monitoring}}
    binding = InternalWorkflow.review_binding(run)
    publication = %{id: "published", binding: binding, review_refs: %{"example/store" => "pr-1"}}
    %{run: %{run | publication: publication}}
  end

  test "deduplicates a snapshot and includes edited findings as a different event", %{run: run} do
    snapshot = snapshot(run, [@event])
    assert {:ok, first} = InternalReviewMonitor.select(run, snapshot)
    assert {:ok, ^first} = InternalReviewMonitor.select(run, snapshot)
    seen = %{run | review_feedback: %{history: first.events, pending: nil, reworking: false}}
    assert InternalReviewMonitor.context(seen).seen_events == first.events
    assert {:ok, nil} = InternalReviewMonitor.select(seen, snapshot)
    edited = put_in(snapshot["events"], [%{@event | "body" => "Handle the empty and missing responses."}])
    assert {:ok, updated} = InternalReviewMonitor.select(seen, edited)
    refute updated.id == first.id
  end

  test "rejects a stale, partial or foreign snapshot", %{run: run} do
    for invalid <- [
          %{"complete" => false},
          %{"complete" => true, "targets" => [], "events" => []},
          snapshot(run, [%{@event | "head" => "amended"}]),
          snapshot(run, [%{@event | "kind" => "unknown"}]),
          snapshot(run, [%{@event | "body" => "  "}]),
          snapshot(run, [%{@event | "body" => String.duplicate("x", 4097)}]),
          snapshot(run, [%{@event | "repository" => "foreign", "head" => nil}]),
          snapshot(run, [@event, %{@event | "body" => "different version"}]),
          snapshot(run, [@event, @event])
        ] do
      assert {:error, :review_observation_unconfirmed} = InternalReviewMonitor.select(run, invalid)
    end
  end

  test "matches the Python event contract with Unicode and control characters", %{run: run} do
    fixture = Path.expand("../support/review_event.json", __DIR__) |> File.read!() |> Jason.decode!()
    assert {:ok, feedback} = InternalReviewMonitor.select(run, snapshot(run, [fixture["event"]]))
    assert feedback.events == [fixture["sha256"]]
  end

  test "consumed findings do not exhaust the new batch limit", %{run: run} do
    events = Enum.map(1..35, &%{@event | "id" => "seen-#{&1}"})

    hashes =
      Enum.flat_map(events, fn event ->
        {:ok, selected} = InternalReviewMonitor.select(run, snapshot(run, [event]))
        selected.events
      end)

    seen = %{run | review_feedback: %{history: hashes, pending: nil, reworking: false}}
    assert {:ok, feedback} = InternalReviewMonitor.select(seen, snapshot(run, events ++ [@event]))
    assert length(feedback.events) == 1
    assert {:error, :review_observation_unconfirmed} = InternalReviewMonitor.select(run, snapshot(run, events))
  end

  test "stages both actor labels and invalidates approval only after the confirmed projection", %{run: run} do
    bot = %{@event | "id" => "bot-comment", "kind" => "ai", "author" => "configured-bot"}
    {:ok, feedback} = InternalReviewMonitor.select(run, snapshot(run, [@event, bot]))
    feedback = Map.put(feedback, :findings_ref, "findings")
    assert {:ok, pending} = InternalWorkflow.stage_review_feedback(run, feedback)
    assert pending.artifact == run.artifact and pending.demo_ref == "demo"
    assert pending.review_feedback.pending.labels == ["ai", "human"]
    assert {:error, :invalid_review_feedback} = InternalWorkflow.resume_review_feedback(pending, "stale")
    assert {:ok, ready} = InternalWorkflow.resume_review_feedback(pending, feedback.id)
    assert ready.status == :ready and ready.phase == :implementation
    assert ready.run_id == run.run_id and ready.correction.artifact == run.artifact
    assert ready.publication == nil and ready.demo_ref == nil and ready.review_ref == nil
    assert {:error, :invalid_review_feedback} = InternalWorkflow.resume_review_feedback(ready, feedback.id)
    assert {:error, :invalid_review_feedback} = InternalWorkflow.stage_review_feedback(ready, feedback)
    seen = %{run | review_feedback: ready.review_feedback}
    assert {:error, :invalid_review_feedback} = InternalWorkflow.stage_review_feedback(seen, feedback)
  end

  defp snapshot(run, events) do
    %{"complete" => true, "targets" => Jason.decode!(Jason.encode!(InternalReviewMonitor.context(run).targets)), "events" => events}
  end
end
