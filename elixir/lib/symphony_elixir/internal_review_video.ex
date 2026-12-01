defmodule SymphonyElixir.InternalReviewVideo do
  @moduledoc "Stages a revision-bound native Linear video before projecting the review state."

  alias SymphonyElixir.Linear.InternalPilot, as: Linear

  @video ~r/^!?\[(?<label>[^\]\n]+)\]\(<?(?<url>https:\/\/uploads\.linear\.app\/[-\/A-Za-z0-9_]+(?:\.mp4)?)>?\)$/m
  @kind "linear-inline-review-v1"
  @modes %{"project" => :project, "api_demo" => :api_demo, "ui_filter" => :ui_filter, "ui_sort" => :ui_sort}

  @spec embed(String.t()) :: String.t()
  def embed(markdown) do
    Regex.replace(@video, markdown, fn _match, label, url -> "![#{label}](#{url})" end)
  end

  @spec encode(Linear.scope(), Linear.item(), atom(), String.t(), String.t()) :: String.t()
  def encode(scope, item, mode, revision, description) do
    Jason.encode!(%{
      kind: @kind,
      mode: mode,
      revision: revision,
      team: item.team_id,
      title: item.issue.title,
      original: item.issue.description,
      description: description,
      progress: scope.progress_id,
      review: scope.review_id
    })
  end

  @spec decode(term()) :: {:ok, map()} | :error
  def decode(checkpoint) when is_binary(checkpoint) do
    with {:ok, %{"kind" => @kind, "mode" => mode, "description" => description} = intent} <- Jason.decode(checkpoint),
         {:ok, mode} <- Map.fetch(@modes, mode),
         true <- is_binary(description) and videos(description) != [] do
      {:ok, Map.put(intent, "mode", mode)}
    else
      _unconfirmed -> :error
    end
  end

  def decode(_checkpoint), do: :error

  @spec publish(Linear.scope(), map(), (-> boolean())) :: {:ok, Linear.item()} | {:error, atom()}
  def publish(scope, intent, candidate_current?) do
    with true <- candidate_current?.(),
         {:ok, item} <- Linear.read(scope) do
      advance(scope, item, intent, candidate_current?)
    else
      false -> {:error, :pilot_review_source_changed}
      {:error, _unconfirmed} -> {:error, :pilot_review_transition_unconfirmed}
    end
  end

  defp advance(scope, item, intent, candidate_current?) do
    case observe(scope, item, intent) do
      :complete ->
        {:ok, item}

      :staged ->
        promote(scope, intent, candidate_current?)

      :original ->
        _response = Linear.stage_review(scope, intent["description"])

        case Linear.read(scope) do
          {:ok, current} -> observe_stage(scope, current, intent, candidate_current?)
          _unconfirmed -> {:error, :pilot_review_transition_unconfirmed}
        end

      :changed ->
        {:error, :pilot_review_source_changed}
    end
  end

  defp observe_stage(scope, item, intent, candidate_current?) do
    case observe(scope, item, intent) do
      :complete -> {:ok, item}
      :staged -> promote(scope, intent, candidate_current?)
      :original -> {:error, :pilot_review_transition_unconfirmed}
      :changed -> {:error, :pilot_review_source_changed}
    end
  end

  defp promote(scope, intent, candidate_current?) do
    if candidate_current?.() do
      _response = Linear.move_to_review(scope, nil)

      with {:ok, item} <- Linear.read(scope),
           :complete <- observe(scope, item, intent) do
        {:ok, item}
      else
        _unconfirmed -> {:error, :pilot_review_transition_unconfirmed}
      end
    else
      {:error, :pilot_review_source_changed}
    end
  end

  defp observe(scope, item, intent) do
    if scope_matches?(scope, item, intent) do
      stage(item.state_id, item.issue.description, intent)
    else
      :changed
    end
  end

  defp scope_matches?(scope, item, intent) do
    scope.progress_id == intent["progress"] and scope.review_id == intent["review"] and
      item.team_id == intent["team"] and item.issue.title == intent["title"]
  end

  defp stage(state, body, %{"progress" => state, "original" => body}), do: :original

  defp stage(state, body, %{"progress" => state, "description" => expected}),
    do: if(same_description?(body, expected), do: :staged, else: :changed)

  defp stage(state, body, %{"review" => state, "description" => expected}),
    do: if(same_description?(body, expected), do: :complete, else: :changed)

  defp stage(_state, _body, _intent), do: :changed

  @spec same_description?(term(), String.t()) :: boolean()
  def same_description?(body, expected) when is_binary(body) do
    videos(body) == videos(expected) and canonical(body) == canonical(expected)
  end

  def same_description?(_body, _expected), do: false

  defp videos(body), do: Regex.scan(@video, body, capture: ["url"]) |> List.flatten()

  defp canonical(body) do
    media = Regex.replace(@video, body, fn _match, _label, url -> "[video](#{url})" end)
    checks = Regex.replace(~r/^- \[X\] /m, media, "- [x] ")

    ~r/^(\*\*Offline checks passed \(\d+\/\d+\)\*\*)\n+(- \[x\] )/m
    |> Regex.replace(checks, "\\1\n\\2")
    |> String.trim_trailing()
  end
end
