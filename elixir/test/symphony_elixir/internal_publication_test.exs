defmodule SymphonyElixir.InternalPublicationTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{InternalPublication, InternalWorkflow}

  @repo "example/store"
  @binding %{issue_id: "issue", source_revision: "jira-revision", heads: %{@repo => %{base: "base", head: "head"}}}
  @reviewers ["alice", "bob"]
  @pull %{
    "repository" => @repo,
    "base" => "base",
    "head" => "head",
    "state" => "open",
    "draft" => true,
    "ref" => "pr-123",
    "required" => @reviewers,
    "satisfied" => ["alice"]
  }

  test "reconciles lost acknowledgements and preserves completed effects across calls" do
    {request, claim} = adapter()
    run = approved()

    assert {:ok, %{review_refs: %{@repo => "pr-123"}, qa_ref: "qa-1"}} = InternalPublication.publish(run, request, claim)
    assert {:ok, _publication} = InternalPublication.publish(run, request, claim)
    assert mutations() == [:mark_ready, {:request_reviews, ["bob"]}, :write_qa]
  end

  test "does not publish before approval or with a stale head" do
    {request, claim} = adapter(%{@pull | "head" => "different"})
    pending = %{approved() | phase: :human_review}
    assert {:error, :publication_not_approved} = InternalPublication.publish(pending, request, claim)
    assert {:error, :publication_head_changed} = InternalPublication.publish(approved(), request, claim)
    assert mutations() == []
  end

  test "holds a previously attempted Jira write until readback is authoritative" do
    {request, _claim} = adapter()
    already_claimed = fn "intent" -> {:error, :publication_qa_unconfirmed} end
    assert {:error, :publication_qa_unconfirmed} = InternalPublication.publish(approved(), request, already_claimed)
    assert mutations() == [:mark_ready, {:request_reviews, ["bob"]}]
  end

  defp approved do
    %InternalWorkflow{
      issue_id: "issue",
      project_id: "project",
      run_id: "run",
      requirements_revision: "requirements",
      policy_revision: "policy",
      phase: :code_complete,
      publication: %{id: "intent", binding: @binding}
    }
  end

  defp adapter(pull \\ @pull) do
    Process.put(:pull, pull)
    Process.put(:mutations, [])

    request = fn
      :observe_pull, %{target: %{repository: @repo}} ->
        {:ok, Process.get(:pull)}

      :mark_ready, %{ref: "pr-123"} ->
        record(:mark_ready)
        Process.put(:pull, Map.put(Process.get(:pull), "draft", false))
        {:error, :lost_ack}

      :request_reviews, %{ref: "pr-123", reviewers: reviewers} ->
        record({:request_reviews, reviewers})
        Process.put(:pull, Map.put(Process.get(:pull), "satisfied", @reviewers))
        {:error, :lost_ack}

      :observe_qa, %{id: "intent"} ->
        {:ok, Process.get(:qa, %{"status" => "missing"})}

      :write_qa, %{id: "intent"} ->
        record(:write_qa)
        Process.put(:qa, %{"status" => "verified", "intent" => "intent", "ref" => "qa-1"})
        {:error, :lost_ack}
    end

    {request, fn "intent" -> :ok end}
  end

  defp record(effect), do: Process.put(:mutations, [effect | Process.get(:mutations)])
  defp mutations, do: Enum.reverse(Process.get(:mutations))
end
