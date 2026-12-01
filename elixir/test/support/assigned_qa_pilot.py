"""Exercise QA queue admission, recording recovery and Linear projection in the built daemon."""

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request
from uuid import NAMESPACE_URL, uuid4, uuid5


TEAM, LABEL, TODO, PROGRESS, REVIEW = (str(uuid4()) for _ in range(5))
JIRA = "https://jira.example.test/browse/QA-1"
KEY = "a" * 64
PROVIDERS = ("codex", "gemini", "claude")


def issue(identifier, tagged=True):
    return {
        "id": str(uuid4()), "identifier": identifier, "title": identifier, "url": f"https://linear.example.test/{identifier}",
        "description": JIRA, "createdAt": identifier, "archivedAt": None, "state": state(TODO, "Todo"),
        "team": {"id": TEAM}, "project": {"slugId": "qa-test"},
        "labels": {"nodes": [{"id": LABEL}] if tagged else []},
    }


def state(identifier, name):
    return {"id": identifier, "name": name}


def private_json(path, data):
    path.write_text(json.dumps(data))
    path.chmod(0o600)


def executable(path, script):
    path.write_text(script)
    path.chmod(0o700)


def setup_runner(root):
    path = root / "record"
    executable(path, """#!/usr/bin/env python3
import hashlib, json, pathlib, sys
from uuid import NAMESPACE_URL, uuid5
root = pathlib.Path(sys.argv[1])
plan = json.load(sys.stdin)
with (root / "recorder-called").open("x") as called:
    called.write(plan["source_revision"])
video = b"synthetic video fixture"
(root / "assigned-qa.mp4").write_bytes(video)
case = {"criterion": plan["source"]["criteria"][0], "outcome": "passed", "observed": "Result observed", "start_ms": 0, "end_ms": 500}
receipt = {"source_revision": plan["source_revision"], "build_before": "test-build", "build_after": "test-build",
           "cursor_visible": True, "video_sha256": hashlib.sha256(video).hexdigest(), "cases": [case],
           "attachment_id": str(uuid5(NAMESPACE_URL, root.name)),
           "video_url": f"https://uploads.linear.app/{root.name}/qa.mp4"}
receipt_file = root / "assigned-qa-receipt.json"
receipt_file.write_text(json.dumps(receipt))
receipt_file.chmod(0o600)
""")
    return path, hashlib.sha256(path.read_bytes()).hexdigest()


def setup_case(root, item):
    workspace = root / "jobs" / item["id"]
    workspace.mkdir(mode=0o700)
    scope = {"project": "qa-test", "repositories": ["sample"], "data_class": "synthetic"}
    probe = root / "identity"
    executable(probe, f"""#!/usr/bin/env python3
import json, sys, time
now = int(time.time() * 1000)
print(json.dumps({{"type":"profile_identity","result":{{"version":1,"provider":sys.argv[1],"account_key":"{KEY}",
"observed_at_ms":now,"expires_at_ms":now+30000}}}}))
""")
    enrollment = root / "enrollment.json"
    profiles = [
        {"id": provider, "provider": provider, "account_key": KEY,
         "scopes": [{**scope, "workspace_policy": "isolated", "access": "read"}],
         "options": [{"model": "test", "effort": None, "capabilities": ["test", "review"]}]}
        for provider in PROVIDERS
    ]
    private_json(enrollment, {"version": 1, "probe": str(probe), "profiles": profiles, "bindings": {p: p for p in PROVIDERS}})
    runner = root / "analyze"
    executable(runner, """#!/bin/sh
printf '%s\n' '{"type":"project","result":{"summary":"Coverage note"}}'
""")
    source = {"ticket": JIRA, "candidate": "test-head", "deployed_build": "test-build", "environment": "sandbox",
              "deployment_evidence": "Synthetic deployment", "original_demo": "Overview",
              "demo_observations": "Actual sandbox screen", "diff": "Change the response", "criteria": ["Shows the response"]}
    private_json(workspace / "request.json", {"workspace": str(workspace), "runner": str(runner),
                 "enrollment": str(enrollment), "scope": scope, "source": source})
    return workspace


class TrackerHandler(BaseHTTPRequestHandler):
    cards = {}
    attachments = {}
    checked_attachments = set()

    def log_message(self, *_args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        query, args = request["query"], request["variables"]
        if "SymphonyAssignedQAPoll" in query:
            data = {"issues": {"nodes": [item for item in self.cards.values() if item["state"]["name"] != "Human Review"],
                               "pageInfo": {"hasNextPage": False}}}
        elif "SymphonyAssignedQARead" in query:
            data = {"issue": self.cards[args["id"]],
                    "progress": {**state(PROGRESS, "In Progress"), "type": "started", "team": {"id": TEAM}},
                    "review": {**state(REVIEW, "Human Review"), "type": "started", "team": {"id": TEAM}}}
        elif "SymphonyAssignedQAAttachment" in query:
            attachment = self.attachments.get(args["id"])
            if attachment:
                self.checked_attachments.add(attachment["issue"]["id"])
            data = {"attachments": {"nodes": [attachment] if attachment else []}}
        elif "SymphonyAssignedQAUpdate" in query:
            item = self.cards[args["id"]]
            fields = args["input"]
            new_state = fields["stateId"]
            if new_state == REVIEW:
                assert item["id"] in self.checked_attachments
            self.cards[item["id"]] = {**item, "description": fields["description"],
                                      "state": state(new_state, "In Progress" if new_state == PROGRESS else "Human Review")}
            data = {"issueUpdate": {"success": True, "issue": {"id": item["id"]}}}
        else:
            raise AssertionError("unexpected GraphQL request")
        response = json.dumps({"data": data}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)


def main():
    tracker = ThreadingHTTPServer(("127.0.0.1", 0), TrackerHandler)
    with tempfile.TemporaryDirectory(prefix="symphony-assigned-qa-") as directory, tracker:
        root = Path(directory)
        (root / "jobs").mkdir()
        tags = [issue("QA-1"), issue("QA-2", tagged=False), issue("QA-3"), issue("QA-4"), issue("QA-5"), issue("QA-6")]
        TrackerHandler.cards = {item["id"]: item for item in tags}
        first, untagged, interrupted, unattached, wrong_card, wrong_url = [item["id"] for item in tags]
        def attachment(issued_for, attached_to, filename):
            identifier = str(uuid5(NAMESPACE_URL, issued_for))
            return identifier, {"id": identifier, "url": f"https://uploads.linear.app/{issued_for}/{filename}",
                                "issue": {"id": attached_to}}
        TrackerHandler.attachments = dict([attachment(first, first, "qa.mp4"), attachment(wrong_card, untagged, "qa.mp4"),
                                           attachment(wrong_url, wrong_url, "other.mp4")])
        TrackerHandler.checked_attachments.clear()
        workspace = setup_case(root, tags[0])
        pending = setup_case(root, tags[2])
        setup_case(root, tags[3])
        setup_case(root, tags[4])
        setup_case(root, tags[5])
        (pending / "assigned-qa-recording").mkdir()
        recorder, sha = setup_runner(root)
        executable(root / "ffprobe", """#!/bin/sh
printf '%s\n' '{"format":{"format_name":"mp4","duration":"1.000"},"streams":[{"codec_type":"video"}]}'
""")
        threading.Thread(target=tracker.serve_forever, daemon=True).start()
        with socket.socket() as port_socket:
            port_socket.bind(("127.0.0.1", 0))
            port = port_socket.getsockname()[1]
        workflow = root / "WORKFLOW.md"
        workflow.write_text(f"""---
tracker:
  kind: linear
  endpoint: http://127.0.0.1:{tracker.server_port}/graphql
  api_key: mock
  project_slug: qa-test
  active_states: [Todo, In Progress]
workspace:
  root: {root}/jobs
polling:
  interval_ms: 200
agent:
  assigned_qa:
    team_id: {TEAM}
    label_id: {LABEL}
    in_progress_state_id: {PROGRESS}
    human_review_state_id: {REVIEW}
    recorder:
      path: {recorder}
      sha256: {sha}
server:
  host: 127.0.0.1
  port: {port}
---
Fixture.
""")
        log = root / "daemon.log"
        with log.open("wb") as output, subprocess.Popen(
            ["./bin/symphony", "--i-understand-that-this-will-be-running-without-the-usual-guardrails",
             "--logs-root", str(root / "logs"), str(workflow)],
            env={**os.environ, "PATH": f"{root}{os.pathsep}{os.environ['PATH']}"},
            stdout=output, stderr=output,
        ) as daemon:
            try:
                deadline = time.monotonic() + 30
                while daemon.poll() is None and time.monotonic() < deadline:
                    try:
                        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v1/state", timeout=1) as response:
                            snapshot = json.load(response)
                        waiting = {row["issue_id"]: row["error"] for row in snapshot["blocked"]}
                        if (TrackerHandler.cards[first]["state"]["id"] == REVIEW and interrupted in waiting and
                                all("did not find the verified QA video" in waiting.get(ident, "")
                                    for ident in (unattached, wrong_card, wrong_url))):
                            break
                    except OSError:
                        pass
                    time.sleep(0.2)
                else:
                    raise AssertionError(log.read_text()[-6_000:])
                assert TrackerHandler.cards[untagged]["state"]["id"] == TODO
                assert TrackerHandler.cards[interrupted]["state"]["id"] == PROGRESS
                assert all(TrackerHandler.cards[ident]["state"]["id"] == PROGRESS for ident in (unattached, wrong_card, wrong_url))
                assert not (pending / "recorder-called").exists()
                assert (workspace / "recorder-called").is_file()
                assert "1 cases, 0 failed" in TrackerHandler.cards[first]["description"]
                packet = json.loads((workspace / "assigned-qa-plan.json").read_text())
                assert [report["provider"] for report in packet["analyses"]] == list(PROVIDERS)
                print("Assigned QA queue: scoped dispatch, three roles, acceptance and interrupted recording passed")
            finally:
                daemon.terminate()


if __name__ == "__main__":
    main()
