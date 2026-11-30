#!/usr/bin/env python3
"""Focused regression cases for the public GitHub review adapter."""

import copy
import hashlib
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "support"))
from review_monitor import UPDATE, event_hash, project_changes, select_findings


def comment(identity="comment-1", author="review-bot"):
    return {
        "id": identity, "body": "Handle the missing response.", "url": "https://github.com/example/store/pull/1",
        "updatedAt": "2026-11-30T12:00:00Z", "isMinimized": False, "state": "SUBMITTED", "replyTo": None,
        "author": {"login": author, "__typename": "Bot" if author == "review-bot" else "User"},
        "commit": {"oid": "head"}, "originalCommit": {"oid": "head"}, "pullRequestReview": {"id": "review-1"},
    }


class ReviewMonitorTest(unittest.TestCase):
    def setUp(self):
        self.pull = {
            "reviews": {"nodes": [], "pageInfo": {"hasPreviousPage": False}},
            "reviewThreads": {"nodes": [], "pageInfo": {"hasNextPage": False}},
        }

    def findings(self):
        return select_findings(self.pull, "example/store", "head", {"reviewer"}, {"review-bot"})

    def thread(self, item):
        thread = {
            "id": "thread", "isResolved": False, "isOutdated": False,
            "comments": {"nodes": [item], "pageInfo": {"hasNextPage": False}},
        }
        self.pull["reviewThreads"]["nodes"] = [thread]
        return thread

    def test_ignores_resolved_outdated_minimized_draft_and_untrusted_comments(self):
        thread = self.thread(comment())
        self.assertEqual(len(self.findings()), 1)
        for key in ("isResolved", "isOutdated"):
            thread[key] = True
            self.assertEqual(self.findings(), [])
            thread[key] = False
        for key, value in (
            ("isMinimized", True), ("state", "PENDING"), ("replyTo", {"id": "parent"}),
            ("originalCommit", {"oid": "old-head"}), ("author", {"login": "stranger", "__typename": "User"}),
        ):
            item = comment()
            item[key] = value
            self.thread(item)
            self.assertEqual(self.findings(), [])

    def test_only_latest_formal_review_from_allowed_actor_blocks(self):
        old = comment(author="reviewer")
        old.update(state="CHANGES_REQUESTED", submittedAt="2026-11-30T12:00:00Z")
        approved = {**old, "id": "review-2", "state": "APPROVED", "submittedAt": "2026-11-30T13:00:00Z"}
        self.pull["reviews"]["nodes"] = [approved, old]
        self.assertEqual(self.findings(), [])
        approved["state"] = "DISMISSED"
        self.assertEqual(self.findings(), [])
        self.pull["reviews"]["nodes"] = [old]
        self.assertEqual(self.findings()[0]["kind"], "human")
        old["commit"]["oid"] = "old-head"
        self.assertEqual(self.findings(), [])

    def test_refuses_partial_thread_and_review_history(self):
        self.thread(comment())
        for node, key in (
            (self.pull["reviews"], "hasPreviousPage"),
            (self.pull["reviewThreads"], "hasNextPage"),
            (self.pull["reviewThreads"]["nodes"][0]["comments"], "hasNextPage"),
        ):
            node["pageInfo"][key] = True
            with self.assertRaises(ValueError):
                self.findings()
            node["pageInfo"][key] = False

    def test_edited_findings_keep_their_identity_and_current_content(self):
        item = comment()
        self.thread(item)
        first = copy.deepcopy(self.findings()[0])
        item["body"] = "Handle both the missing and the empty responses."
        item["updatedAt"] = "2026-11-30T13:00:00Z"
        updated = self.findings()[0]
        self.assertEqual(first["id"], updated["id"])
        self.assertNotEqual(first["body"], updated["body"])

    def test_empty_formal_summary_uses_its_inline_findings(self):
        review = comment(identity="review-1", author="reviewer")
        review.update(state="CHANGES_REQUESTED", body="", submittedAt="2026-11-30T12:00:00Z")
        self.pull["reviews"]["nodes"] = [review]
        self.thread(comment(author="reviewer"))
        self.assertEqual(len(self.findings()), 1)
        self.pull["reviewThreads"]["nodes"][0]["comments"]["nodes"][0]["pullRequestReview"]["id"] = "other"
        with self.assertRaises(ValueError):
            self.findings()

    def test_push_does_not_treat_an_old_thread_as_a_new_current_head_finding(self):
        item = comment()
        item["originalCommit"]["oid"] = "previous-head"
        self.thread(item)
        self.assertEqual(self.findings(), [])

    def test_event_hash_matches_the_elixir_wire_contract(self):
        fixture = json.loads(Path(__file__).with_name("review_event.json").read_text())
        self.assertEqual(event_hash(fixture["event"]), fixture["sha256"])


class ReviewProjectionTest(unittest.TestCase):
    def setUp(self):
        self.config = {
            "viewer_id": "viewer", "workspace_id": "workspace", "team_id": "team", "project_id": "project",
            "in_progress_state_id": "progress", "human_review_state_id": "review",
            "ai_label_id": "ai-label", "human_label_id": "human-label",
        }
        self.profile = {"review_monitor": {"linear": self.config}}
        self.old = {"id": "seen", "body": "Already handled."}
        self.current = {"id": "new", "body": "Handle the empty response también."}
        self.request = {
            "issue_id": "issue", "seen_events": [event_hash(self.old)],
            "feedback": {
                "id": "feedback", "labels": ["human"], "events": [event_hash(self.current)],
                "description_sha256": hashlib.sha256(b"Source requirements").hexdigest(),
            },
        }
        self.data = {
            "viewer": {"id": "viewer"}, "organization": {"id": "workspace"},
            "issue": {
                "id": "issue", "description": "Source requirements", "archivedAt": None,
                "team": {"id": "team"}, "project": {"id": "project"}, "state": {"id": "review"},
                "labels": {"nodes": [{"id": "unrelated"}], "pageInfo": {"hasNextPage": False}},
            },
            "ai": {"id": "ai-label", "name": "AI Changes Requested", "team": None},
            "human": {"id": "human-label", "name": "Human Changes Requested", "team": {"id": "team"}},
            "progress": {"id": "progress", "name": "In Progress", "type": "started", "team": {"id": "team"}},
        }
        self.writes = []

    def graphql(self, query, variables):
        if query == UPDATE:
            self.writes.append(variables)
            self.data["issue"]["state"] = {"id": variables["input"]["stateId"]}
            self.data["issue"]["labels"]["nodes"] = [{"id": value} for value in variables["input"]["labelIds"]]
            return {"issueUpdate": {"success": True}}
        return copy.deepcopy(self.data)

    def test_projection_preserves_unrelated_labels_and_ignores_consumed_versions(self):
        with patch("review_monitor.linear_client", return_value=self.graphql), patch(
            "review_monitor.observe_reviews", return_value={"events": [self.old, self.current]}
        ):
            result = project_changes("project_review_changes", self.request, self.profile)
        self.assertEqual(result, {"id": "feedback", "state": "in_progress", "labels": ["human"]})
        self.assertEqual(len(self.writes), 1)
        self.assertEqual(self.writes[0]["input"]["labelIds"], ["human-label", "unrelated"])

    def test_changed_findings_hold_the_projection_before_a_write(self):
        with patch("review_monitor.linear_client", return_value=self.graphql), patch(
            "review_monitor.observe_reviews", return_value={"events": []}
        ), self.assertRaises(ValueError):
            project_changes("project_review_changes", self.request, self.profile)
        self.assertEqual(self.writes, [])

    def test_reconciles_an_applied_write_without_repeating_it(self):
        self.data["issue"]["state"]["id"] = "progress"
        self.data["issue"]["labels"]["nodes"].append({"id": "human-label"})
        with patch("review_monitor.linear_client", return_value=self.graphql), patch(
            "review_monitor.observe_reviews", side_effect=AssertionError("Projection is already applied.")
        ):
            for action in ("project_review_changes", "observe_review_projection"):
                self.assertEqual(project_changes(action, self.request, self.profile)["state"], "in_progress")
        self.assertEqual(self.writes, [])


if __name__ == "__main__":
    unittest.main()
