#!/usr/bin/env python3
"""Readiness policy and tracker reconciliation regressions using synthetic data."""

import copy
import hashlib
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "support"))
from readiness import GateDrift, approvals, branch_requirements, checks_pass, environment_matches, observation, observe, project, trusted_workflows
from review_monitor import UPDATE


def pull():
    review = {"id": "review", "state": "APPROVED", "submittedAt": "2026-11-30T12:00:00Z",
              "author": {"login": "reviewer", "__typename": "User"}, "commit": {"oid": "head"}}
    check = {"__typename": "CheckRun", "id": "check", "name": "unit", "status": "COMPLETED",
             "conclusion": "SUCCESS", "startedAt": "2026-11-30T12:00:00Z", "checkSuite": {"app": {"databaseId": 123}}}
    return {
        "id": "pr", "state": "OPEN", "isDraft": False, "headRefOid": "head", "baseRefOid": "base",
        "baseRefName": "main", "reviewDecision": "APPROVED", "author": {"login": "implementer"},
        "baseRef": {"branchProtectionRule": {"requiredApprovingReviewCount": 1, "requiresCodeOwnerReviews": False,
                                              "requiredStatusChecks": [{"context": "unit", "app": {"databaseId": 123}}]}},
        "reviews": {"nodes": [review], "pageInfo": {"hasPreviousPage": False}},
        "reviewThreads": {"nodes": [], "pageInfo": {"hasNextPage": False}},
        "commits": {"nodes": [{"commit": {"oid": "head", "statusCheckRollup": {
            "contexts": {"nodes": [check], "pageInfo": {"hasNextPage": False}}}}}]},
    }


class GateTest(unittest.TestCase):
    def test_latest_human_approval_must_match_the_head_and_exclude_the_author(self):
        source = pull()
        self.assertTrue(approvals(source, {"reviewer"}, 1))
        self.assertTrue(approvals(source, {"reviewer", "second-reviewer"}, 1))
        self.assertFalse(approvals(source, {"reviewer", "second-reviewer"}, 1, {"second-reviewer"}))
        item = source["reviews"]["nodes"][0]
        for key, value in (("state", "DISMISSED"), ("state", "CHANGES_REQUESTED"),
                           ("commit", {"oid": "old"}), ("author", {"login": "reviewer", "__typename": "Bot"})):
            changed = copy.deepcopy(source)
            changed["reviews"]["nodes"][0][key] = value
            self.assertFalse(approvals(changed, {"reviewer"}, 1))
        source["author"]["login"] = "reviewer"
        self.assertFalse(approvals(source, {"reviewer"}, 1))
        source["author"]["login"] = "implementer"
        source["reviews"]["nodes"].append({**item, "id": "latest", "state": "DISMISSED", "submittedAt": "2026-11-30T13:00:00Z"})
        self.assertFalse(approvals(source, {"reviewer"}, 1))
        self.assertFalse(approvals(pull(), {"reviewer"}, 2))

    def test_checks_require_the_pinned_app_latest_success_and_complete_rollup(self):
        source = pull()
        policy = [{"name": "unit", "app_id": 123}]
        self.assertTrue(checks_pass(source, policy, {("unit", 123)}))
        contexts = source["commits"]["nodes"][0]["commit"]["statusCheckRollup"]["contexts"]
        item = contexts["nodes"][0]
        for key, value in (("status", "IN_PROGRESS"), ("conclusion", "FAILURE"), ("startedAt", None),
                           ("checkSuite", {"app": {"databaseId": 999}})):
            previous = item[key]
            item[key] = value
            self.assertFalse(checks_pass(source, policy, {("unit", 123)}))
            item[key] = previous
        self.assertFalse(checks_pass(source, policy, {("unknown", 123)}))
        self.assertFalse(checks_pass(source, policy, {("unit", 999)}))
        contexts["nodes"].append({**item, "id": "new", "status": "QUEUED", "startedAt": None})
        self.assertFalse(checks_pass(source, policy, set()))
        contexts["nodes"].pop()
        contexts["pageInfo"]["hasNextPage"] = True
        self.assertFalse(checks_pass(source, policy, set()))

    def test_branch_rules_can_strengthen_but_not_weaken_the_private_policy(self):
        rules = [
            {"type": "pull_request", "parameters": {"required_approving_review_count": 2, "require_code_owner_review": True}},
            {"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "integration", "integration_id": 456}]}},
        ]
        with patch("readiness.gh", return_value=rules):
            minimum, required, owners = branch_requirements("example/store", pull())
        self.assertEqual(minimum, 2)
        self.assertTrue(owners)
        self.assertEqual(required, {("unit", 123), ("integration", 456)})
        with patch("readiness.gh", return_value=[{"type": "required_workflows"}]), self.assertRaises(ValueError):
            branch_requirements("example/store", pull())

    def test_latest_environment_deployment_and_status_must_match_candidate_and_actor(self):
        policy = {"name": "qa", "url": "https://qa.example.test", "actors": ["deployer"]}
        deployment = {"id": 1, "sha": "head", "environment": "qa", "created_at": "2026-11-30T12:00:00Z", "creator": {"login": "deployer"}}
        status = {"id": 2, "state": "success", "environment_url": policy["url"], "created_at": "2026-11-30T12:00:00Z", "creator": {"login": "deployer"}}
        with patch("readiness.gh", side_effect=[[deployment], [status]]):
            ready, receipt = environment_matches("example/store", "head", policy)
        self.assertTrue(ready)
        self.assertEqual(receipt["sha"], "head")
        with patch("readiness.gh", return_value=[deployment, {**deployment, "id": 3, "sha": "another-head"}]):
            self.assertFalse(environment_matches("example/store", "head", policy)[0])
        for changed in ({**status, "state": "inactive"}, {**status, "environment_url": "https://wrong.test"},
                        {**status, "creator": {"login": "untrusted"}}):
            with patch("readiness.gh", side_effect=[[deployment], [changed]]):
                self.assertFalse(environment_matches("example/store", "head", policy)[0])

    def test_workflow_changes_and_truncated_comparisons_cannot_certify_their_own_checks(self):
        target = {"base": "base", "head": "head"}
        for files in ([{"filename": ".github/workflows/ci.yml"}],
                      [{"filename": "moved.yml", "previous_filename": ".github/workflows/ci.yml"}],
                      [{"filename": "src/file"}] * 300):
            with patch("readiness.gh", return_value={"files": files}):
                self.assertFalse(trusted_workflows("example/store", target))


class ObservationTest(unittest.TestCase):
    def setUp(self):
        self.pull = pull()
        self.request = {"id": "cycle", "targets": [{"repository": "example/store", "base": "base", "head": "head"}],
                        "review_refs": {"example/store": "https://github.com/example/store/pull/1"}, "qa_ref": "qa-current"}
        self.profile = {
            "github": {"viewer": "owner", "repositories": {"example/store": {"id": "pr", "number": 1, "reviewers": ["reviewer"], "base_branch": "main"}}},
            "readiness": {"repositories": {"example/store": {"branches": {"main": {
                "minimum_approvals": 1, "checks": [{"name": "unit", "app_id": 123}], "environment": {}}}}}},
        }

    def observe(self, qa=None):
        qa = qa or {"status": "verified", "intent": "cycle", "ref": "qa-current"}
        with patch("readiness.gh", return_value={"login": "owner"}), patch(
            "readiness.github_query", return_value={"repository": {"pullRequest": self.pull}}
        ), patch("readiness.branch_requirements", return_value=(1, {("unit", 123)}, False)), patch(
            "readiness.trusted_workflows", return_value=True
        ), patch("readiness.environment_matches", return_value=(True, {"sha": "head"})), patch("readiness.jira_action", return_value=qa):
            return observe(self.request, self.profile)

    def test_all_gates_and_current_qa_receipt_are_bound(self):
        result = self.observe()
        self.assertTrue(all(result[key] for key in ("approvals", "checks", "threads", "environment")))
        with self.assertRaises(ValueError):
            self.observe({"status": "verified", "intent": "previous-cycle", "ref": "qa-current"})

    def test_unresolved_threads_on_old_heads_still_block_readiness(self):
        self.pull["reviewThreads"]["nodes"] = [{"id": "old-thread", "isResolved": False}]
        self.assertFalse(self.observe()["threads"])

    def test_wrong_branch_head_and_partial_observations_hold(self):
        for key, value in (("baseRefName", "other"), ("headRefOid", "amended"), ("isDraft", True)):
            original = self.pull[key]
            self.pull[key] = value
            with self.assertRaises(ValueError):
                self.observe()
            self.pull[key] = original
        self.pull["reviews"]["pageInfo"]["hasPreviousPage"] = True
        with self.assertRaises(ValueError):
            self.observe()

    def test_only_confirmed_drift_is_a_negative_gate_and_access_failure_remains_unknown(self):
        with patch("readiness.observe", side_effect=GateDrift("candidate_changed")):
            self.assertFalse(observation(self.request, self.profile)["approvals"])
        with patch("readiness.observe", side_effect=OSError("Service unavailable")), self.assertRaises(OSError):
            observation(self.request, self.profile)


class ProjectionTest(unittest.TestCase):
    def setUp(self):
        self.config = {"viewer_id": "viewer", "workspace_id": "workspace", "team_id": "team", "project_id": "project",
                       "in_progress_state_id": "progress", "human_review_state_id": "review",
                       "ai_label_id": "ai", "human_label_id": "human"}
        self.profile = {"review_monitor": {"linear": self.config}, "readiness": {"linear": {"ready_for_test_state_id": "ready"}}}
        self.request = {"id": "cycle", "issue_id": "issue", "targets": [{"repository": "example/store", "base": "base", "head": "head"}],
                        "readiness": {"description_sha256": hashlib.sha256(b"Source").hexdigest()}}
        self.issue = {"id": "issue", "description": "Source", "archivedAt": None, "project": {"id": "project"},
                      "team": {"id": "team"}, "state": {"id": "review"},
                      "labels": {"nodes": [{"id": "human"}, {"id": "unrelated"}], "pageInfo": {"hasNextPage": False}}}
        self.writes = []
        self.lost_ack = False

    def graphql(self, query, variables):
        if query == UPDATE:
            self.writes.append(variables)
            self.issue["state"]["id"] = variables["input"]["stateId"]
            self.issue["labels"]["nodes"] = [{"id": item} for item in variables["input"]["labelIds"]]
            if self.lost_ack:
                raise OSError("Lost acknowledgement after applied write")
            return {"issueUpdate": {"success": True}}
        if "SymphonyReadyState" in query:
            return {"workflowState": {"id": "ready", "name": "Ready for Test", "type": "started", "team": {"id": "team"}}}
        return copy.deepcopy({"viewer": {"id": "viewer"}, "organization": {"id": "workspace"}, "issue": self.issue,
                              "ai": {"id": "ai", "name": "AI Changes Requested", "team": None},
                              "human": {"id": "human", "name": "Human Changes Requested", "team": None},
                              "progress": {"id": "progress", "name": "In Progress", "type": "started", "team": {"id": "team"}}})

    def call(self, action, gates=True):
        with patch("readiness.linear_client", return_value=self.graphql), patch(
            "readiness.observe", return_value={key: gates for key in ("approvals", "checks", "threads", "environment")}
        ), patch("readiness.github_action", return_value={}):
            return project(action, self.request, self.profile)

    def test_ready_projection_removes_only_correction_labels_and_recovers_lost_ack(self):
        self.lost_ack = True
        with self.assertRaises(OSError):
            self.call("project_ready")
        self.assertEqual(self.call("observe_ready_projection")["state"], "ready_for_test")
        self.assertEqual(self.call("project_ready")["state"], "ready_for_test")
        self.assertEqual(len(self.writes), 1)
        self.assertEqual(self.issue["labels"]["nodes"], [{"id": "unrelated"}])

    def test_failed_gates_and_changed_description_prevent_a_write(self):
        with self.assertRaises(ValueError):
            self.call("project_ready", gates=False)
        self.issue["description"] = "Edited"
        with self.assertRaises(ValueError):
            self.call("project_ready")
        self.assertEqual(self.writes, [])

    def test_readiness_can_be_withdrawn_without_coding_or_deployment_effects(self):
        self.issue["state"]["id"] = "ready"
        self.assertEqual(self.call("withdraw_ready")["state"], "human_review")
        self.assertEqual(self.writes[0]["input"]["stateId"], "review")
        self.assertEqual(self.call("observe_withdrawal")["state"], "human_review")

    def test_qa_readback_rechecks_github_even_if_in_progress_is_already_applied(self):
        self.issue["state"]["id"] = "progress"
        self.request["feedback"] = self.request.pop("readiness")
        with patch("readiness.github_action", side_effect=ValueError("Remote head changed")), self.assertRaises(ValueError):
            project("observe_qa_projection", self.request, self.profile)
        self.assertEqual(self.writes, [])


if __name__ == "__main__":
    unittest.main()
