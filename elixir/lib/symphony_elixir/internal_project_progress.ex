defmodule SymphonyElixir.InternalProjectProgress do
  @moduledoc "Renders the verified project phase and a bounded understanding excerpt in Linear."

  alias SymphonyElixir.InternalReviewVideo

  @phases [
    understanding: "Understanding",
    investigation: "Investigation",
    planning: "Planning",
    implementation: "Implementation",
    validation: "Validation",
    review: "Independent Review",
    demo: "Demo",
    human_review: "Human Review"
  ]
  @section ~r/\n\n## Symphony workflow\n\n\*\*Current phase: .*?\n\n---(?=\n|\z)/s
  @review_heading "\n\n# Symphony review evidence\n\n"
  @behavior_lines ~r/^\s*(?:[-*]\s+)?\**(?<label>Current|Expected)\s*:\**\s*(?<text>[^\n]+)/mi

  @doc "Removes only the managed workflow section when comparing the operator's input."
  @spec source(String.t()) :: String.t()
  def source(body) do
    case String.split(String.trim_trailing(Regex.replace(@section, body, "", global: false)), "\n", parts: 2) do
      [link, notes] -> link <> "\n\n" <> String.trim_leading(notes)
      [link] -> link
    end
  end

  @doc "Replaces the managed review evidence while retaining the operator's notes."
  @spec review(String.t(), atom(), String.t() | nil, String.t()) :: String.t()
  def review(body, phase, understanding, evidence) do
    link = body |> String.split("\n", parts: 2) |> hd()
    legacy = link <> "\n\n" <> evidence

    if InternalReviewVideo.same_description?(body, legacy) do
      legacy
    else
      original = body |> source() |> String.split(@review_heading, parts: 2) |> hd()
      render(original, phase, understanding) <> @review_heading <> evidence
    end
  end

  @spec render(String.t(), atom(), String.t() | nil) :: String.t()
  def render(body, phase, understanding) do
    completed = @phases |> Enum.take_while(fn {key, _label} -> key != phase end) |> Keyword.keys()

    checklist =
      Enum.map_join(@phases, "\n", fn {key, label} ->
        mark = if key in completed, do: "x", else: " "
        "- [#{mark}] #{label}"
      end)

    section = "## Symphony workflow\n\n**Current phase: #{Keyword.fetch!(@phases, phase)}**\n\n#{checklist}#{explanation(understanding)}\n\n---"

    # Put the checklist directly below the Jira source link. Preserve notes
    # before and after the block when an operator edits the description.
    case String.split(source(body), "\n", parts: 2) do
      [link, notes] -> link <> "\n\n" <> section <> "\n\n" <> String.trim_leading(notes)
      [link] -> link <> "\n\n" <> section
    end
  end

  defp explanation(nil), do: ""

  defp explanation(understanding) do
    summary =
      case Jason.decode(understanding) do
        {:ok, %{"summary" => value}} when is_binary(value) -> value
        _plain_text -> understanding
      end

    lines =
      @behavior_lines
      |> Regex.scan(summary, capture: ["label", "text"])
      |> Enum.take(6)
      |> Enum.map(fn [label, value] -> "#{String.capitalize(label)}: #{plain(value, 260)}" end)

    # Linear treats names such as logger.info as links in regular paragraphs.
    # Keep the verified excerpt literal for both display and readback.
    paragraphs = if lines == [], do: [plain(summary, 650)], else: lines
    excerpt = Enum.map_join(paragraphs, "\n\n", &wrap/1)
    "\n\n### Understanding\n\n```text\n#{excerpt}\n```"
  end

  defp wrap(line) do
    {lines, remaining} =
      line
      |> String.split()
      |> Enum.reduce({[], ""}, fn word, {lines, current} ->
        cond do
          current == "" -> {lines, word}
          String.length(current) + String.length(word) < 84 -> {lines, current <> " " <> word}
          true -> {[current | lines], word}
        end
      end)

    [remaining | lines] |> Enum.reverse() |> Enum.join("\n")
  end

  defp plain(value, limit) do
    value
    |> String.replace(~r/[*`]/u, "")
    |> String.replace(~r/[\p{C}\[\]<>#|]/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, limit)
  end
end
