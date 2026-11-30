defmodule SymphonyElixir.InternalReviewMonitor do
  @moduledoc "Validates exact-head review snapshots and reconciles their tracker projection."

  alias SymphonyElixir.{InternalPublication, InternalWorkflow}

  @spec context(InternalWorkflow.t()) :: map()
  def context(%{publication: %{id: id, binding: binding, review_refs: refs}} = run) do
    targets = binding.heads |> Enum.sort() |> Enum.map(fn {repo, commits} -> Map.put(commits, :repository, repo) end)
    seen = if run.review_feedback, do: run.review_feedback.history, else: []

    %{id: id, issue_id: binding.issue_id, source_revision: binding.source_revision, targets: targets}
    |> Map.merge(%{review_refs: refs, seen_events: seen})
  end

  @spec observe(InternalWorkflow.t(), Path.t(), Path.t()) :: {:ok, map() | nil} | {:error, atom()}
  def observe(run, workspace, runner) do
    with {:ok, snapshot} <- InternalPublication.invoke(workspace, runner, :observe_reviews, context(run)) do
      select(run, snapshot)
    end
  end

  @spec select(InternalWorkflow.t(), map()) :: {:ok, map() | nil} | {:error, :review_observation_unconfirmed}
  def select(%{phase: :review_monitoring, publication: %{binding: binding}} = run, snapshot) do
    with %{"complete" => true, "targets" => targets, "events" => events} <- snapshot,
         true <- targets == Jason.decode!(Jason.encode!(context(run).targets)),
         true <- is_list(events) and length(events) <= 96,
         true <- Enum.all?(events, &valid_event?(&1, binding.heads)),
         identities = Enum.map(events, &{&1["repository"], &1["id"]}),
         true <- identities == Enum.uniq(identities),
         hashes = Enum.map(events, &event_digest/1),
         true <- length(Enum.uniq(hashes)) == length(hashes) do
      seen = if run.review_feedback, do: run.review_feedback.history, else: []
      findings = events |> Enum.reject(&(event_digest(&1) in seen)) |> Enum.sort_by(&event_digest/1)
      if length(findings) <= 32, do: selection(run, findings), else: {:error, :review_observation_unconfirmed}
    else
      _unconfirmed -> {:error, :review_observation_unconfirmed}
    end
  end

  def select(_run, _snapshot), do: {:error, :review_observation_unconfirmed}

  defp selection(_run, []), do: {:ok, nil}

  defp selection(run, events) do
    digests = Enum.map(events, &event_digest/1)
    labels = events |> Enum.map(& &1["kind"]) |> Enum.uniq() |> Enum.sort()
    summary = Enum.map_join(events, "\n", &"[#{&1["kind"]}] #{&1["author"]} #{&1["ref"]}\n#{&1["body"]}")
    id = digest(Jason.encode!([run.publication.id, digests]))
    {:ok, %{id: id, events: digests, labels: labels, summary: summary, binding: run.publication.binding}}
  end

  @spec project(InternalWorkflow.t(), Path.t(), Path.t()) :: :ok | {:changed, map()} | {:error, atom()}
  def project(%{review_feedback: %{pending: pending}} = run, workspace, runner) do
    case observe(run, workspace, runner) do
      {:ok, %{id: id}} when id == pending.id -> project_current(run, workspace, runner)
      {:ok, %{} = changed} -> {:changed, changed}
      {:ok, nil} -> {:error, :review_feedback_withdrawn}
      _unconfirmed -> {:error, :review_projection_unconfirmed}
    end
  end

  defp project_current(%{review_feedback: %{pending: pending}} = run, workspace, runner) do
    input = Map.put(context(run), :feedback, pending)
    _response = InternalPublication.invoke(workspace, runner, :project_review_changes, input)

    with {:ok, %{"id" => id, "state" => "in_progress", "labels" => labels}} when id == pending.id <-
           InternalPublication.invoke(workspace, runner, :observe_review_projection, input),
         true <- Enum.sort(labels) == pending.labels do
      confirm_projection(run, workspace, runner)
    else
      _unconfirmed -> {:error, :review_projection_unconfirmed}
    end
  end

  defp confirm_projection(%{review_feedback: %{pending: pending}} = run, workspace, runner) do
    case observe(run, workspace, runner) do
      {:ok, %{id: id}} when id == pending.id -> :ok
      {:ok, %{} = changed} -> {:changed, changed}
      {:ok, nil} -> {:error, :review_feedback_withdrawn}
      _unconfirmed -> {:error, :review_projection_unconfirmed}
    end
  end

  defp valid_event?(%{"id" => id, "kind" => kind, "repository" => repo, "head" => head, "author" => author, "ref" => ref, "updated_at" => updated, "body" => body} = event, heads) do
    map_size(event) == 8 and kind in ["ai", "human"] and is_binary(repo) and is_binary(head) and
      Map.has_key?(heads, repo) and get_in(heads, [repo, :head]) == head and
      Enum.all?([id, author, ref, updated], &(is_binary(&1) and byte_size(&1) in 1..1024)) and
      valid_body?(body)
  end

  defp valid_event?(_event, _heads), do: false

  defp valid_body?(body),
    do: is_binary(body) and byte_size(body) in 1..4096 and String.valid?(body) and String.trim(body) != ""

  defp event_digest(event) do
    event
    |> Enum.sort()
    |> Enum.map(fn {key, value} -> [frame(key), frame(value)] end)
    |> IO.iodata_to_binary()
    |> digest()
  end

  defp frame(value), do: [Integer.to_string(byte_size(value)), ":", value]

  defp digest(value), do: Base.encode16(:crypto.hash(:sha256, value), case: :lower)
end
