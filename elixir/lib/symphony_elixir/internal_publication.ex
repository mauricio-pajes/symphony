defmodule SymphonyElixir.InternalPublication do
  @moduledoc "Reconciles Code Complete effects against the owner-approved candidate."

  alias SymphonyElixir.{HeadlessAgent, InternalWorkflow}

  @type request :: (atom(), map() -> {:ok, map()} | {:error, term()})
  @type claim :: (String.t() -> :ok | {:error, atom()})

  @spec publish(InternalWorkflow.t(), request(), claim()) :: {:ok, map()} | {:error, atom()}
  def publish(
        %{phase: :code_complete, qa_feedback: nil, publication: %{id: id, binding: %{heads: heads} = binding}},
        request,
        claim
      ) do
    targets = heads |> Enum.sort() |> Enum.map(fn {repo, commits} -> Map.put(commits, :repository, repo) end)
    context = %{id: id, issue_id: binding.issue_id, source_revision: binding.source_revision, targets: targets}

    with {:ok, _pulls} <- observe_all(targets, request, context),
         :ok <- reconcile_pulls(targets, request, context),
         {:ok, ready} <- observe_all(targets, request, context),
         {:ok, refs} <- review_refs(ready),
         {:ok, qa_ref} <- reconcile_qa(request, context, claim),
         {:ok, observed} <- observe_all(targets, request, context),
         {:ok, ^refs} <- review_refs(observed) do
      {:ok, %{id: id, binding: binding, review_refs: refs, qa_ref: qa_ref}}
    else
      {:error, _reason} = error -> error
      _changed -> {:error, :publication_review_unconfirmed}
    end
  end

  def publish(_run, _request, _claim), do: {:error, :publication_not_approved}

  @spec run(InternalWorkflow.t(), Path.t(), Path.t(), Path.t()) :: {:ok, map()} | {:error, atom()}
  def run(run, workspace, runner, journal_root) do
    request = &invoke(workspace, runner, &1, &2)

    publish(run, request, &claim_qa(journal_root, &1))
  end

  @spec invoke(Path.t(), Path.t(), atom(), map()) :: {:ok, map()} | {:error, :publication_adapter_unavailable}
  def invoke(workspace, runner, operation, input) do
    prompt = Jason.encode!(Map.put(input, :operation, operation))

    with {:ok, result} <- HeadlessAgent.isolated(:publication_runner, [runner], workspace, prompt, 25_000),
         {:ok, evidence} when is_map(evidence) <- Jason.decode(result) do
      {:ok, evidence}
    else
      _unconfirmed -> {:error, :publication_adapter_unavailable}
    end
  end

  defp observe_all(targets, request, context) do
    Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, pulls} ->
      case observe_pull(request, context, target) do
        {:ok, pull} -> {:cont, {:ok, [pull | pulls]}}
        error -> {:halt, error}
      end
    end)
  end

  defp observe_pull(request, context, %{repository: repo, base: base, head: head} = target) do
    case request.(:observe_pull, Map.put(context, :target, target)) do
      {:ok, %{"repository" => ^repo, "base" => ^base, "head" => ^head, "state" => "open"} = pull} ->
        if valid_pull?(pull), do: {:ok, pull}, else: {:error, :publication_review_unconfirmed}

      {:ok, _stale} ->
        {:error, :publication_head_changed}

      {:error, _unavailable} ->
        {:error, :publication_adapter_unavailable}
    end
  end

  defp valid_pull?(%{"draft" => draft, "ref" => ref, "required" => required, "satisfied" => satisfied}) do
    is_boolean(draft) and reference?(ref) and required != [] and
      valid_reviewers?(required) and valid_reviewers?(satisfied)
  end

  defp valid_pull?(_invalid), do: false

  defp valid_reviewers?(reviewers) when is_list(reviewers) and length(reviewers) <= 100,
    do: Enum.all?(reviewers, &reference?/1) and Enum.uniq(reviewers) == reviewers

  defp valid_reviewers?(_invalid), do: false
  defp reference?(ref), do: is_binary(ref) and byte_size(ref) in 1..240 and String.valid?(ref)

  defp reconcile_pulls(targets, request, context) do
    Enum.reduce_while(targets, :ok, fn target, :ok ->
      with {:ok, pull} <- observe_pull(request, context, target),
           {:ok, ready} <- ready_pull(pull, target, request, context),
           :ok <- request_reviews(ready, target, request, context) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp ready_pull(%{"draft" => false} = pull, _target, _request, _context), do: {:ok, pull}

  defp ready_pull(%{"ref" => ref}, target, request, context) do
    input = Map.merge(context, %{target: target, ref: ref})
    _response = request.(:mark_ready, input)

    case observe_pull(request, context, target) do
      {:ok, %{"ref" => ^ref, "draft" => false} = pull} -> {:ok, pull}
      {:error, _reason} = error -> error
      _unconfirmed -> {:error, :publication_review_unconfirmed}
    end
  end

  defp request_reviews(%{"ref" => ref} = pull, target, request, context) do
    case missing_reviewers(pull) do
      [] ->
        :ok

      missing ->
        input = Map.merge(context, %{target: target, ref: ref, reviewers: missing})
        _response = request.(:request_reviews, input)

        with {:ok, %{"ref" => ^ref, "draft" => false} = current} <- observe_pull(request, context, target),
             [] <- missing_reviewers(current) do
          :ok
        else
          {:error, _reason} = error -> error
          _unconfirmed -> {:error, :publication_review_unconfirmed}
        end
    end
  end

  defp reconcile_qa(request, %{id: id} = context, claim) do
    case observe_qa(request, context) do
      :missing ->
        write_qa(request, context, claim, id)

      observed ->
        observed
    end
  end

  defp write_qa(request, context, claim, id) do
    with :ok <- claim.(id) do
      _response = request.(:write_qa, context)

      case observe_qa(request, context) do
        :missing -> {:error, :publication_qa_unconfirmed}
        observed -> observed
      end
    end
  end

  defp observe_qa(request, %{id: id} = context) do
    case request.(:observe_qa, context) do
      {:ok, %{"status" => "missing"}} -> :missing
      {:ok, %{"status" => "verified", "intent" => ^id, "ref" => ref}} when is_binary(ref) -> {:ok, ref}
      _unconfirmed -> {:error, :publication_qa_unconfirmed}
    end
  end

  defp review_refs(observed) do
    if Enum.all?(observed, &(&1["draft"] == false and missing_reviewers(&1) == [])) do
      {:ok, Map.new(observed, &{&1["repository"], &1["ref"]})}
    else
      {:error, :publication_review_unconfirmed}
    end
  end

  defp missing_reviewers(%{"required" => required, "satisfied" => satisfied}), do: required -- satisfied

  defp claim_qa(directory, id) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, id) do
      claim_file(Path.join(directory, "publication-#{id}.qa"))
    else
      {:error, :publication_qa_unconfirmed}
    end
  end

  defp claim_file(path) do
    with {:ok, claim} <- :file.open(String.to_charlist(path), [:write, :raw, :exclusive]) do
      try do
        with :ok <- :file.sync(claim),
             {:ok, directory} <- :file.open(String.to_charlist(Path.dirname(path)), [:read, :directory, :raw]) do
          try do
            :file.sync(directory)
          after
            :file.close(directory)
          end
        end
      after
        :file.close(claim)
      end
    end
    |> case do
      :ok -> :ok
      _unconfirmed -> {:error, :publication_qa_unconfirmed}
    end
  end
end
