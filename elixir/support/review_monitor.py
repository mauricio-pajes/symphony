#!/usr/bin/env python3
"""Read current-head GitHub findings and reconcile a scoped Linear correction."""

import hashlib
import json
import subprocess
import sys
from urllib.request import Request, build_opener

from code_complete import NoRedirect, authorize, gh, github_action, github_query, private_file

REVIEWS = """
query SymphonyReviewMonitor($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      id state headRefOid baseRefOid
      reviews(last: 100) {
        nodes { id state body url submittedAt updatedAt author { login __typename } commit { oid } }
        pageInfo { hasPreviousPage }
      }
      reviewThreads(first: 100) {
        nodes {
          id isResolved isOutdated
          comments(first: 100) {
            nodes {
              id body url updatedAt isMinimized state replyTo { id }
              author { login __typename } originalCommit { oid } pullRequestReview { id }
            }
            pageInfo { hasNextPage }
          }
        }
        pageInfo { hasNextPage }
      }
    }
  }
}
"""

ISSUE = """
query SymphonyReviewProjection($id: String!, $ai: String!, $human: String!, $state: String!) {
  viewer { id }
  organization { id }
  issue(id: $id) {
    id title description archivedAt project { id } team { id } state { id }
    labels(first: 100) { nodes { id } pageInfo { hasNextPage } }
  }
  ai: issueLabel(id: $ai) { id name team { id } }
  human: issueLabel(id: $human) { id name team { id } }
  progress: workflowState(id: $state) { id name type team { id } }
}
"""
UPDATE = """
mutation SymphonyReviewChanges($id: String!, $input: IssueUpdateInput!) {
  issueUpdate(id: $id, input: $input) { success }
}
"""


def event(item, kind, repository, head):
    body = item["body"]
    if not isinstance(body, str) or not body.strip() or len(body.encode()) > 4096:
        raise ValueError("A requested change must contain bounded findings.")
    return {
        "id": item["id"], "kind": kind, "repository": repository, "head": head,
        "author": item["author"]["login"], "updated_at": item["updatedAt"],
        "ref": item["url"], "body": body,
    }


def select_findings(pull, repository, head, people, bots):
    reviews, threads = pull["reviews"], pull["reviewThreads"]
    if reviews["pageInfo"]["hasPreviousPage"] or threads["pageInfo"]["hasNextPage"]:
        raise ValueError("Review monitoring requires a complete bounded result.")
    latest = {}
    for review in sorted(reviews["nodes"], key=lambda item: (item["submittedAt"] or "", item["id"])):
        author = review.get("author")
        if author and review["state"] in {"APPROVED", "CHANGES_REQUESTED", "DISMISSED"}:
            latest[author["login"].lower()] = review
    findings = []
    empty_reviews, inline_reviews = set(), set()
    for login, review in latest.items():
        if review["state"] == "CHANGES_REQUESTED" and (review.get("commit") or {}).get("oid") == head:
            kind = actor_kind(review["author"], people, bots)
            if kind:
                if review["body"].strip():
                    findings.append(event(review, kind, repository, head))
                else:
                    empty_reviews.add(review["id"])
    for thread in threads["nodes"]:
        comments = thread["comments"]
        if comments["pageInfo"]["hasNextPage"]:
            raise ValueError("A review thread is incomplete.")
        if thread["isResolved"] or thread["isOutdated"]:
            continue
        for comment in comments["nodes"]:
            author = comment.get("author")
            if (not author or comment["isMinimized"] or comment["state"] != "SUBMITTED" or comment["replyTo"]
                    or (comment.get("originalCommit") or {}).get("oid") != head):
                continue
            kind = actor_kind(author, people, bots)
            if kind:
                findings.append(event(comment, kind, repository, head))
                inline_reviews.add((comment.get("pullRequestReview") or {}).get("id"))
    if empty_reviews.difference(inline_reviews):
        raise ValueError("A changes-requested review has no current actionable findings.")
    return findings


def actor_kind(author, people, bots):
    login = author["login"].lower()
    if login in bots:
        return "ai"
    if login in people and author["__typename"] == "User":
        return "human"
    return None


def observe_reviews(request, profile):
    config = profile["review_monitor"]
    bots = {value.lower() for value in config["bots"]}
    findings = []
    for target in request["targets"]:
        repo = target["repository"]
        settings = profile["github"]["repositories"][repo]
        current = github_action("observe_pull", {**request, "target": target}, profile)
        if current["ref"] != request["review_refs"][repo]:
            raise ValueError("The configured PR differs from the published review target.")
        owner, repository = repo.split("/")
        pull = github_query(REVIEWS, {"owner": owner, "repo": repository, "number": settings["number"]})["repository"]["pullRequest"]
        if (pull["id"] != settings["id"] or pull["headRefOid"] != target["head"]
                or pull["baseRefOid"] != target["base"] or pull["state"] != "OPEN"):
            raise ValueError("The reviewed pull request has changed.")
        people = {value.lower() for value in settings["reviewers"]}
        if people.intersection(bots):
            raise ValueError("A reviewer cannot have two actor classifications.")
        findings.extend(select_findings(pull, repo, target["head"], people, bots))
    return {"complete": True, "targets": request["targets"], "events": findings}


def linear_client(settings):
    token = private_file(settings["token_file"]).read_text().strip()
    opener = build_opener(NoRedirect())

    def graphql(query, variables):
        body = json.dumps({"query": query, "variables": variables}).encode()
        headers = {"Authorization": token, "Content-Type": "application/json"}
        with opener.open(Request("https://api.linear.app/graphql", data=body, headers=headers), timeout=12) as response:
            payload = json.load(response)
        if payload.get("errors") or not isinstance(payload.get("data"), dict):
            raise ValueError("Linear did not confirm the requested operation.")
        return payload["data"]

    return graphql


def read_projection(request, profile, graphql, allowed_states=()):
    config = profile["review_monitor"]["linear"]
    data = graphql(ISSUE, {
        "id": request["issue_id"], "ai": config["ai_label_id"], "human": config["human_label_id"],
        "state": config["in_progress_state_id"],
    })
    issue = data["issue"]
    if (data["viewer"]["id"] != config["viewer_id"] or data["organization"]["id"] != config["workspace_id"]
            or issue["id"] != request["issue_id"] or issue["team"]["id"] != config["team_id"]
            or (issue["project"] or {}).get("id") != config["project_id"] or issue["archivedAt"]
            or issue["labels"]["pageInfo"]["hasNextPage"]
            or hashlib.sha256((issue["description"] or "").encode()).hexdigest() != request["feedback"]["description_sha256"]):
        raise ValueError("The Linear source has changed.")
    expected = {
        "ai": (config["ai_label_id"], "AI Changes Requested"),
        "human": (config["human_label_id"], "Human Changes Requested"),
    }
    for kind, (label_id, name) in expected.items():
        label = data[kind]
        if label["id"] != label_id or label["name"].lower() != name.lower() or label["team"] not in (None, {"id": config["team_id"]}):
            raise ValueError("The configured feedback label differs from Linear.")
    progress = data["progress"]
    if (progress["id"] != config["in_progress_state_id"] or progress["type"] != "started"
            or progress["team"]["id"] != config["team_id"]):
        raise ValueError("The configured state differs from Linear.")
    if issue["state"]["id"] not in (config["human_review_state_id"], config["in_progress_state_id"], *allowed_states):
        raise ValueError("The issue is outside the review correction states.")
    return issue


def project_changes(action, request, profile):
    settings = profile["review_monitor"]["linear"]
    graphql = linear_client(settings)
    issue = read_projection(request, profile, graphql)
    expected = {settings[kind + "_label_id"] for kind in request["feedback"]["labels"]}
    present = {label["id"] for label in issue["labels"]["nodes"]}
    if action == "project_review_changes" and (
            issue["state"]["id"] != settings["in_progress_state_id"] or not expected.issubset(present)):
        # The daemon re-observes the same event batch before invoking this operation.
        # Re-read GitHub here too before the tracker write.
        snapshot = observe_reviews(request, profile)
        observed = {event_hash(item) for item in snapshot["events"]}.difference(request["seen_events"])
        if observed != set(request["feedback"]["events"]):
            raise ValueError("Review findings changed before the Linear projection.")
        graphql(UPDATE, {"id": request["issue_id"], "input": {
            "stateId": settings["in_progress_state_id"], "labelIds": sorted(present.union(expected)),
        }})
        issue = read_projection(request, profile, graphql)
        present = {label["id"] for label in issue["labels"]["nodes"]}
    if issue["state"]["id"] == settings["in_progress_state_id"] and expected.issubset(present):
        return {"id": request["feedback"]["id"], "state": "in_progress", "labels": request["feedback"]["labels"]}
    return {"state": "pending"}


def event_hash(item):
    framed = bytearray()
    for key, value in sorted(item.items()):
        for text in (key, value):
            encoded = text.encode("utf-8")
            framed.extend(str(len(encoded)).encode("ascii") + b":" + encoded)
    return hashlib.sha256(framed).hexdigest()


def main():
    profile = json.loads(private_file(sys.argv[1]).read_text())
    request = json.load(sys.stdin)
    authorize(request, profile)
    action = request["operation"]
    if action == "observe_reviews":
        evidence = observe_reviews(request, profile)
    elif action in {"project_review_changes", "observe_review_projection"}:
        evidence = project_changes(action, request, profile)
    else:
        raise ValueError("Unrecognized review monitor operation.")
    print(json.dumps({"type": "publication", "result": evidence}))


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, IndexError):
        sys.exit("The review monitor could not verify the configured operation.")
