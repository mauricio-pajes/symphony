defmodule SymphonyElixir.InternalProjectProgressTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.InternalProjectProgress, as: Progress

  @link "[https://jira.example.test/browse/EX-1](<https://jira.example.test/browse/EX-1>)"

  test "replaces the previous checklist and preserves notes" do
    original = @link <> "\n\nKeep the operator's notes."
    first = Progress.render(original, :understanding, nil)
    assert String.starts_with?(first, @link <> "\n\n## Symphony workflow")
    assert first =~ "**Current phase: Understanding**"
    refute first =~ "- [x]"
    assert first =~ "- [ ] Human Review"

    second = Progress.render(first, :implementation, "**Current:** Logs include request data.\n**Expected:** Logs keep metadata.")
    assert Progress.source(second) == original
    assert second =~ "- [x] Understanding\n- [x] Investigation\n- [x] Planning\n- [ ] Implementation"
    assert second =~ "### Understanding\n\n```text\nCurrent: Logs include request data."
    assert second =~ "Expected: Logs keep metadata."
    assert second == Progress.render(second, :implementation, "**Current:** Logs include request data.\n**Expected:** Logs keep metadata.")
  end

  test "shows bounded preview for wrapped or unstructured understanding and preserves the review gate" do
    understanding = Jason.encode!(%{summary: "An unstructured **summary**. " <> String.duplicate("a", 900)})
    rendered = Progress.render(@link, :human_review, understanding)
    assert rendered =~ "An unstructured summary."
    assert rendered =~ String.duplicate("a", 625)
    refute rendered =~ String.duplicate("a", 626)
    assert rendered =~ "- [x] Demo\n- [ ] Human Review"
    assert Progress.source(rendered) == @link
  end

  test "renders and verifies review evidence without discarding notes or duplicating the checklist" do
    body = @link <> "\n\nUse the local sandbox for the demo."
    evidence = "## Acceptance criteria\n\n- [x] Logs keep metadata.\n\n## Demo\n\n![Demo (MP4)](https://uploads.linear.app/test/video.mp4)\n"
    demo = Progress.render(body, :demo, "Current: logger.info records payloads.")
    review = Progress.review(demo, :human_review, "Current: logger.info records payloads.", evidence)

    assert review =~ "- [x] Demo\n- [ ] Human Review"
    assert review =~ "Current: logger.info records payloads.\n```"
    assert review =~ "Use the local sandbox for the demo.\n\n# Symphony review evidence"
    assert review == Progress.review(review, :human_review, "Current: logger.info records payloads.", evidence)
    assert Progress.review(@link <> "\n\n" <> evidence, :human_review, nil, evidence) == @link <> "\n\n" <> evidence
  end
end
