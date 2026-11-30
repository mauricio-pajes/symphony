#!/usr/bin/env python3
"""GitHub and Jira adapter for the trusted Symphony Code Complete runner."""

import base64
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, build_opener

from linear_video import NoRedirect

PULL = """
query SymphonyCodeCompletePull($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    nameWithOwner
    pullRequest(number: $number) {
      id state isDraft headRefOid baseRefOid
      reviewRequests(first: 100) {
        nodes { requestedReviewer { ... on User { login } } }
        pageInfo { hasNextPage }
      }
      reviews(last: 100) {
        nodes { author { login } commit { oid } state }
        pageInfo { hasPreviousPage }
      }
    }
  }
}
"""
READY = """
mutation SymphonyCodeCompleteReady($id: ID!) {
  markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { id } }
}
"""
COMMIT = re.compile(r"[0-9a-f]{40}")
REPO = re.compile(r"[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+")
UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
INTENT = re.compile(r"[0-9a-f]{64}")
LOGIN = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})")
NUMBER = re.compile(r"[0-9]{1,20}")


def private_file(path):
    path = Path(path)
    if not path.is_absolute() or path.is_symlink():
        raise ValueError("An absolute private file is required.")
    info, parent = path.stat(), path.parent.stat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
            or info.st_nlink != 1 or parent.st_uid != os.getuid() or parent.st_mode & 0o077):
        raise ValueError("The publication profile and credentials must be owner-private.")
    return path


def gh(*args, body=None):
    command = ["gh", "api", "--hostname", "github.com", *args]
    payload = None
    if body is not None:
        command.extend(("--input", "-"))
        payload = json.dumps(body)
    call = subprocess.run(command, input=payload, text=True, capture_output=True, check=True, timeout=12)
    return json.loads(call.stdout)


def github_query(query, variables):
    result = gh("graphql", "--method", "POST", body={"query": query, "variables": variables})
    if result.get("errors"):
        raise ValueError("GitHub did not verify the publication request.")
    return result["data"]


def read_pull(repo, commits, number, expected_id, reviewers):
    owner, repository = repo.split("/")
    result = github_query(PULL, {"owner": owner, "repo": repository, "number": number})["repository"]
    pull = result["pullRequest"]
    if (result["nameWithOwner"].lower() != repo.lower() or pull["state"] != "OPEN" or pull["id"] != expected_id
            or pull["headRefOid"] != commits["head"] or pull["baseRefOid"] != commits["base"]):
        raise ValueError("The configured pull request has moved or closed.")

    pending = pull["reviewRequests"]
    reviewed = pull["reviews"]
    if pending["pageInfo"]["hasNextPage"] or reviewed["pageInfo"]["hasPreviousPage"]:
        raise ValueError("GitHub returned a partial review history.")
    logins = {(entry["requestedReviewer"] or {}).get("login", "").lower() for entry in pending["nodes"]}
    logins.update(
        (entry["author"] or {}).get("login", "").lower()
        for entry in reviewed["nodes"]
        if (entry["commit"] or {}).get("oid") == commits["head"]
        and entry["state"] in {"APPROVED", "CHANGES_REQUESTED", "COMMENTED"}
    )
    return pull["id"], {
        "repository": repo,
        "base": commits["base"],
        "head": commits["head"],
        "state": "open",
        "draft": pull["isDraft"],
        "ref": f"https://github.com/{repo}/pull/{number}",
        "required": reviewers,
        "satisfied": sorted(logins.intersection(reviewers)),
    }


def github_action(action, request, profile):
    target = request["target"]
    repo = target["repository"]
    config = profile["github"]["repositories"][repo]
    number = config["number"]
    reviewers = sorted({reviewer.lower() for reviewer in config["reviewers"]})
    if (not REPO.fullmatch(repo) or type(number) is not int or number <= 0
            or not reviewers or not all(LOGIN.fullmatch(reviewer) for reviewer in reviewers)):
        raise ValueError("The GitHub publication target is invalid.")
    if gh("user")["login"].lower() != profile["github"]["viewer"].lower():
        raise ValueError("The active GitHub account differs from the publication profile.")

    node_id, current = read_pull(repo, target, number, config["id"], reviewers)
    if action == "observe_pull":
        return current
    if request["ref"] != current["ref"]:
        raise ValueError("The requested GitHub PR differs from the pinned target.")
    if action == "mark_ready":
        if current["draft"]:
            github_query(READY, {"id": node_id})
        return {}
    if current["draft"]:
        raise ValueError("The pull request is still a draft.")
    requested = set(request["reviewers"])
    if not requested.issubset(reviewers):
        raise ValueError("The review request contains an unconfigured account.")
    missing = sorted(requested.difference(current["satisfied"]))
    if missing:
        gh(f"repos/{repo}/pulls/{number}/requested_reviewers", "--method", "POST", body={"reviewers": missing})
    return {}


def jira_client(profile):
    origin = urlsplit(profile["origin"])
    issue_id = profile["issue_id"]
    if (origin.scheme != "https" or not re.fullmatch(r"[a-z0-9-]+\.atlassian\.net", origin.netloc)
            or origin.path or origin.query or origin.fragment or not NUMBER.fullmatch(issue_id)):
        raise ValueError("The Jira publication target is invalid.")
    token = private_file(profile["token_file"]).read_text().strip()
    authorization = base64.b64encode(f"{profile['email']}:{token}".encode()).decode()
    opener = build_opener(NoRedirect())

    def jira(path, body=None):
        headers = {"Authorization": f"Basic {authorization}", "Accept": "application/json"}
        payload = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            payload = json.dumps(body).encode()
        with opener.open(Request(f"{profile['origin']}/rest/api/3/{path}", data=payload, headers=headers), timeout=12) as response:
            return json.load(response)

    if jira("myself")["accountId"] != profile["account_id"]:
        raise ValueError("The Jira account differs from the publication profile.")
    issue = jira(f"issue/{issue_id}?fields=project")
    if issue["id"] != issue_id or issue["fields"]["project"]["id"] != profile["project_id"]:
        raise ValueError("The Jira issue differs from the pinned publication target.")
    return jira


def paragraph(text):
    return {"type": "paragraph", "content": [{"type": "text", "text": text}]}


def qa_body(marker, cases):
    if not 1 <= len(cases) <= 20 or any(not isinstance(case, str) or not case.strip() or len(case) > 1000 for case in cases):
        raise ValueError("The QA list must contain scoped steps and expected results.")
    heading = {"type": "heading", "attrs": {"level": 3}, "content": [{"type": "text", "text": "QA List"}]}
    bullets = [{"type": "listItem", "content": [paragraph(case)]} for case in cases]
    return {"type": "doc", "version": 1, "content": [heading, paragraph(marker), {"type": "bulletList", "content": bullets}]}


def matching_comment(jira, path, marker, expected, author):
    matches = []
    offset = 0
    while offset < 1000:
        page = jira(path + "?" + urlencode({"startAt": offset, "maxResults": 100}))
        comments = page["comments"]
        for comment in comments:
            if marker in json.dumps(comment["body"]):
                if comment["body"] != expected or comment["author"]["accountId"] != author:
                    raise ValueError("Jira already contains conflicting publication evidence.")
                matches.append(comment["id"])
        offset += len(comments)
        if offset >= page["total"]:
            if len(matches) > 1:
                raise ValueError("Jira returned duplicate QA comments.")
            return matches[0] if matches else None
        if not comments:
            break
    raise ValueError("Jira comments could not be fully reconciled.")


def jira_action(action, request, profile):
    settings = profile["jira"]
    jira = jira_client(settings)
    path = f"issue/{settings['issue_id']}/comment"
    marker = f"Symphony publication {request['id']}"
    body = qa_body(marker, settings["cases"])
    comment = matching_comment(jira, path, marker, body, settings["account_id"])
    if comment:
        return {"status": "verified", "intent": request["id"], "ref": f"jira-comment:{comment}"}
    if action == "write_qa":
        check_review_targets(request, profile)
        jira(path, {"body": body})
    return {"status": "missing"}


def check_review_targets(request, profile):
    for target in request["targets"]:
        pull = github_action("observe_pull", {**request, "target": target}, profile)
        if pull["draft"] or set(pull["required"]).difference(pull["satisfied"]):
            raise ValueError("The approved GitHub review targets are unconfirmed.")


def authorize(request, profile):
    if (not UUID.fullmatch(request["issue_id"]) or not INTENT.fullmatch(request["id"])
            or request["issue_id"] != profile["linear_issue_id"] or request["source_revision"] != profile["source_revision"]):
        raise ValueError("The publication intent is outside the approved profile.")
    targets = request["targets"]
    if ({target["repository"] for target in targets} != set(profile["github"]["repositories"])
            or len(targets) != len(profile["github"]["repositories"])
            or not all(COMMIT.fullmatch(target["base"]) and COMMIT.fullmatch(target["head"]) for target in targets)):
        raise ValueError("The approved Git revisions differ from the publication profile.")


def main():
    profile = json.loads(private_file(sys.argv[1]).read_text())
    request = json.load(sys.stdin)
    authorize(request, profile)
    action = request["operation"]
    if action in {"observe_pull", "mark_ready", "request_reviews"}:
        if request["target"] not in request["targets"]:
            raise ValueError("The selected PR is outside the approval.")
        evidence = github_action(action, request, profile)
    elif action in {"observe_qa", "write_qa"}:
        evidence = jira_action(action, request, profile)
    else:
        raise ValueError("Unrecognized publication operation.")
    print(json.dumps({"type": "publication", "result": evidence}))


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, IndexError):
        sys.exit("The publication adapter could not verify the configured operation.")
