#!/usr/bin/env python3
"""Observe exact-candidate readiness and reconcile scoped Linear QA states."""

import json
import subprocess
import sys
from urllib.parse import quote, urlencode

from code_complete import authorize, gh, github_action, github_query, jira_action, private_file
from review_monitor import UPDATE, linear_client, read_projection

GATES = """
query SymphonyReadiness($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      id state isDraft headRefOid baseRefOid baseRefName reviewDecision author { login }
      baseRef { branchProtectionRule {
        requiredApprovingReviewCount requiresCodeOwnerReviews
        requiredStatusChecks { context app { databaseId } }
      } }
      reviews(last: 100) {
        nodes { id state submittedAt author { login __typename } commit { oid } }
        pageInfo { hasPreviousPage }
      }
      reviewThreads(first: 100) {
        nodes { id isResolved }
        pageInfo { hasNextPage }
      }
      commits(last: 1) { nodes { commit {
        oid statusCheckRollup { contexts(first: 100) {
          nodes {
            __typename
            ... on CheckRun { id name status conclusion startedAt checkSuite { app { databaseId } } }
            ... on StatusContext { id context state createdAt creator { login } }
          }
          pageInfo { hasNextPage }
        } }
      } } }
    }
  }
}
"""


class GateDrift(ValueError):
    """A complete authoritative read confirms that readiness is no longer valid."""


def approvals(pull, reviewers, minimum, required=()):
    latest = {}
    for review in sorted(pull["reviews"]["nodes"], key=lambda item: (item["submittedAt"] or "", item["id"])):
        actor = review.get("author")
        if actor and review["state"] in {"APPROVED", "CHANGES_REQUESTED", "DISMISSED"}:
            latest[actor["login"].lower()] = review
    accepted = set()
    for login in reviewers:
        review = latest.get(login)
        if (review and review["state"] == "APPROVED" and review["author"]["__typename"] == "User"
                and (review.get("commit") or {}).get("oid") == pull["headRefOid"]
                and login != pull["author"]["login"].lower()):
            accepted.add(login)
    return (bool(reviewers) and set(required).issubset(accepted) and len(accepted) >= max(minimum, 1)
            and pull["reviewDecision"] not in {"CHANGES_REQUESTED", "REVIEW_REQUIRED"})


def checks_pass(pull, configured, required):
    commit, = pull["commits"]["nodes"]
    if commit["commit"]["oid"] != pull["headRefOid"]:
        raise ValueError("The check rollup belongs to another candidate.")
    rollup = commit["commit"]["statusCheckRollup"]
    if not rollup or rollup["contexts"]["pageInfo"]["hasNextPage"] or not configured:
        return False
    pinned = {entry["name"]: entry for entry in configured}
    if len(pinned) != len(configured):
        raise ValueError("Check names must have one trusted source.")
    for name, app in required:
        if name not in pinned or app not in (None, -1, pinned[name].get("app_id")):
            return False
    for name, policy in pinned.items():
        if type(policy.get("app_id")) is int and policy["app_id"] > 0:
            matches = [item for item in rollup["contexts"]["nodes"] if item["__typename"] == "CheckRun"
                       and item["name"] == name
                       and ((item["checkSuite"].get("app") or {}).get("databaseId") == policy["app_id"])]
            if not matches or any(item["status"] != "COMPLETED" or not item["startedAt"] for item in matches):
                return False
            current = max(matches, key=lambda item: (item["startedAt"], item["id"]))
            if current["conclusion"] != "SUCCESS":
                return False
        elif isinstance(policy.get("creator"), str) and policy["creator"]:
            matches = [item for item in rollup["contexts"]["nodes"] if item["__typename"] == "StatusContext"
                       and item["context"] == name and (item.get("creator") or {}).get("login", "").lower() == policy["creator"].lower()]
            if not matches or max(matches, key=lambda item: (item["createdAt"], item["id"]))["state"] != "SUCCESS":
                return False
        else:
            raise ValueError("Each check requires a pinned app or status creator.")
    return True


def branch_requirements(repo, pull):
    protection = (pull["baseRef"] or {}).get("branchProtectionRule") or {}
    minimum = protection.get("requiredApprovingReviewCount") or 0
    codeowners = protection.get("requiresCodeOwnerReviews", False)
    required = {(item["context"], (item.get("app") or {}).get("databaseId"))
                for item in protection.get("requiredStatusChecks") or []}
    rules = gh(f"repos/{repo}/rules/branches/{quote(pull['baseRefName'], safe='')}?per_page=100")
    if not isinstance(rules, list) or len(rules) >= 100:
        raise ValueError("The active branch rules are incomplete.")
    for rule in rules:
        if rule["type"] not in {"pull_request", "required_status_checks", "deletion", "non_fast_forward", "creation", "update", "required_linear_history", "required_signatures"}:
            raise ValueError("This branch gate requires a project-specific readiness observer.")
        if rule["type"] == "pull_request":
            minimum = max(minimum, rule["parameters"]["required_approving_review_count"])
            codeowners |= rule["parameters"].get("require_code_owner_review", False)
        if rule["type"] == "required_status_checks":
            required.update((item["context"], item.get("integration_id")) for item in rule["parameters"]["required_status_checks"])
    return minimum, required, codeowners


def environment_matches(repo, head, policy):
    query = urlencode({"environment": policy["name"], "per_page": 100})
    deployments = gh(f"repos/{repo}/deployments?{query}")
    if not deployments:
        return False, None
    deployment = max(deployments, key=lambda item: (item["created_at"], item["id"]))
    actors = {actor.lower() for actor in policy["actors"]}
    if (deployment["sha"] != head or deployment["environment"] != policy["name"]
            or deployment["creator"]["login"].lower() not in actors):
        return False, {"deployment": deployment["id"], "sha": deployment["sha"]}
    statuses = gh(f"repos/{repo}/deployments/{deployment['id']}/statuses?per_page=100")
    if not statuses:
        return False, {"deployment": deployment["id"], "sha": deployment["sha"]}
    status = max(statuses, key=lambda item: (item["created_at"], item["id"]))
    ready = (status["state"] == "success" and status["environment_url"] == policy["url"]
             and status["creator"]["login"].lower() in actors)
    return ready, {"deployment": deployment["id"], "status": status["id"], "sha": deployment["sha"],
                   "environment": deployment["environment"], "url": status["environment_url"]}


def trusted_workflows(repo, target):
    comparison = gh(f"repos/{repo}/compare/{target['base']}...{target['head']}?per_page=100")
    files = comparison["files"]
    return len(files) < 300 and not any(
        path.startswith(".github/workflows/")
        for item in files for path in (item["filename"], item.get("previous_filename", ""))
    )


def observe(request, profile):
    if gh("user")["login"].lower() != profile["github"]["viewer"].lower():
        raise ValueError("The active GitHub account differs from the readiness profile.")
    gates = dict(approvals=True, checks=True, threads=True, environment=True)
    receipts = {}
    for target in request["targets"]:
        repo = target["repository"]
        settings = profile["github"]["repositories"][repo]
        if f"https://github.com/{repo}/pull/{settings['number']}" != request["review_refs"][repo]:
            raise ValueError("The published review target is unconfirmed.")
        owner, name = repo.split("/")
        pull = github_query(GATES, {"owner": owner, "repo": name, "number": settings["number"]})["repository"]["pullRequest"]
        if (pull["id"] != settings["id"] or pull["headRefOid"] != target["head"] or pull["baseRefOid"] != target["base"]
                or pull["state"] != "OPEN" or pull["isDraft"] or pull["baseRefName"] != settings["base_branch"]):
            raise GateDrift("candidate_changed")
        if pull["reviews"]["pageInfo"]["hasPreviousPage"] or pull["reviewThreads"]["pageInfo"]["hasNextPage"]:
            raise ValueError("Readiness requires complete review observations.")
        policy = profile["readiness"]["repositories"][repo]["branches"][pull["baseRefName"]]
        minimum, required, codeowners = branch_requirements(repo, pull)
        people = {actor.lower() for actor in settings["reviewers"]}
        required_people = {actor.lower() for actor in policy.get("required_reviewers", [])}
        if not required_people.issubset(people):
            raise ValueError("Required reviewers must belong to the approved reviewer profile.")
        gates["approvals"] &= (approvals(pull, people, max(minimum, policy["minimum_approvals"]), required_people)
                               and (not codeowners or pull["reviewDecision"] == "APPROVED"))
        gates["checks"] &= checks_pass(pull, policy["checks"], required) and trusted_workflows(repo, target)
        gates["threads"] &= all(thread["isResolved"] for thread in pull["reviewThreads"]["nodes"])
        environment_ready, deployment = environment_matches(repo, target["head"], policy["environment"])
        gates["environment"] &= environment_ready
        receipts[repo] = {"reviews": pull["reviews"]["nodes"], "checks": pull["commits"]["nodes"], "deployment": deployment}
    qa = jira_action("observe_qa", request, profile)
    if qa.get("status") == "missing":
        raise GateDrift("qa_list_missing")
    if qa.get("status") != "verified" or qa.get("intent") != request["id"] or qa.get("ref") != request["qa_ref"]:
        raise ValueError("The current QA List receipt is unconfirmed.")
    return {**gates, "complete": True, "targets": request["targets"], "review_refs": request["review_refs"],
            "qa_ref": request["qa_ref"], "receipts": receipts}


def observation(request, profile):
    try:
        return observe(request, profile)
    except GateDrift as error:
        return {"complete": True, "targets": request["targets"], "review_refs": request["review_refs"],
                "qa_ref": request["qa_ref"], "approvals": False, "checks": False, "threads": False,
                "environment": False, "drift": str(error)}


def projection_context(request, profile):
    config = profile["review_monitor"]["linear"]
    metadata = request.get("feedback") or request["readiness"]
    # Reuse the existing scoped issue, description, label and state checks.
    view = {**request, "feedback": metadata}
    graphql = linear_client(config)
    ready_id = profile["readiness"]["linear"]["ready_for_test_state_id"]
    raw = graphql("query SymphonyReadyState($id: String!) { workflowState(id: $id) { id name type team { id } } }", {"id": ready_id})
    state = raw["workflowState"]
    if (state["id"] != ready_id or state["name"] != "Ready for Test" or state["type"] != "started"
            or state["team"]["id"] != config["team_id"]):
        raise ValueError("The configured Ready for Test state differs from Linear.")
    issue = read_projection(view, profile, graphql, allowed_states=(ready_id,))
    return graphql, issue


def project(action, request, profile):
    config = profile["review_monitor"]["linear"]
    ready = profile["readiness"]["linear"]["ready_for_test_state_id"]
    destinations = {"ready": (ready, "ready_for_test"), "qa": (config["in_progress_state_id"], "in_progress"),
                    "withdraw": (config["human_review_state_id"], "human_review")}
    kind = "qa" if "qa" in action else "withdraw" if action in {"withdraw_ready", "observe_withdrawal"} else "ready"
    state_id, state = destinations[kind]
    if kind == "qa":
        for target in request["targets"]:
            github_action("observe_pull", {**request, "target": target}, profile)
    graphql, issue = projection_context(request, profile)
    labels = {item["id"] for item in issue["labels"]["nodes"]}
    unwanted = {config["ai_label_id"], config["human_label_id"]} if kind == "ready" else set()
    if action in {"project_ready", "project_qa_changes", "withdraw_ready"} and (
            issue["state"]["id"] != state_id or labels.intersection(unwanted)):
        if kind == "ready":
            proof = observe(request, profile)
            if not all(proof[key] for key in ("approvals", "checks", "threads", "environment")):
                raise ValueError("Readiness changed before the tracker write.")
        graphql(UPDATE, {"id": request["issue_id"], "input": {"stateId": state_id, "labelIds": sorted(labels - unwanted)}})
        _, issue = projection_context(request, profile)
        labels = {item["id"] for item in issue["labels"]["nodes"]}
    if issue["state"]["id"] == state_id and not labels.intersection(unwanted):
        return {"id": request["id"], "state": state, "labels_verified": True}
    return {"state": "pending"}


def main():
    profile = json.loads(private_file(sys.argv[1]).read_text())
    request = json.load(sys.stdin)
    authorize(request, profile)
    action = request["operation"]
    if action == "observe_readiness":
        result = observation(request, profile)
    elif action in {"project_ready", "observe_ready_projection", "project_qa_changes", "observe_qa_projection", "withdraw_ready", "observe_withdrawal"}:
        result = project(action, request, profile)
    else:
        raise ValueError("Unknown readiness operation.")
    print(json.dumps({"type": "publication", "result": result}))


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, IndexError):
        sys.exit("Readiness could not verify the configured operation.")
