#!/usr/bin/env python3
"""Exercise the built operator CLI and recoverable daemon against a local tracker."""

import argparse
import hashlib
import json
import subprocess
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from uuid import UUID

import internal_linear_pilot as pilot

VIEWER = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
WORKSPACE = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
PROJECT = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
TOKEN = hashlib.sha256(b"synthetic operator key").hexdigest()
JIRA_ORIGIN = "https://jira.fixture.test"
identity = [WORKSPACE, pilot.TEAM, PROJECT, JIRA_ORIGIN, "10001"]
ISSUE = str(UUID(bytes=hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode()).digest()[:16], version=4))
pilot.ISSUE = ISSUE


class OperatorFixture(pilot.LinearFixture):
    def __init__(self):
        super().__init__("operator")
        self.exists = False
        self.creation_count = 0
        self.foreign_viewer = False
        self.foreign_issue = False

    def request(self, query, variables):
        if "query SymphonyOperatorScope" in query:
            assert variables == {"project": PROJECT, "state": pilot.TODO}
            return self.data({
                "viewer": {"id": "foreign" if self.foreign_viewer else VIEWER},
                "organization": {"id": WORKSPACE},
                "project": {"id": PROJECT, "slugId": pilot.PROJECT, "archivedAt": None, "teams": {"nodes": [{"id": pilot.TEAM}]}},
                "workflowState": {"id": pilot.TODO, "type": "unstarted", "name": "Todo",
                                  "team": {"id": pilot.TEAM, "archivedAt": None}},
            })
        if "query SymphonyOperatorLookup" in query:
            assert variables["id"] == ISSUE and variables["team"] == pilot.TEAM and variables["project"] == PROJECT
            assert {"description": {"eq": self.jira}} in variables["links"]
            assert {"description": {"startsWith": self.jira + "\n"}} in variables["links"]
            assert all("contains" not in clause["description"] for clause in variables["links"])
            exact = self.connection([self.issue()] if self.exists or self.foreign_issue else [])
            linked = self.connection([self.issue()] if self.exists else [])
            return self.data({"exact": exact, "linked": linked})
        if "query SymphonyOperatorIssue" in query:
            return self.data({"issues": self.connection([self.issue()] if self.exists and variables["id"] == ISSUE else [])})
        if "mutation SymphonyOperatorCreate" in query:
            assert not self.exists, "registration tried a duplicate mutation"
            assert variables["input"] == {
                "id": ISSUE, "title": "Jira " + self.jira.rsplit("/", 1)[-1], "description": self.jira, "teamId": pilot.TEAM,
                "projectId": PROJECT, "stateId": pilot.TODO,
            }, variables
            self.exists = True
            self.creation_count += 1
            return 503, {"errors": [{"message": "Create applied but response lost"}]}
        if "query SymphonyPilotIssue" in query and not self.exists:
            return self.data({
                "issues": {"nodes": []},
                "workflowState": {"id": pilot.REVIEW, "name": "Human Review", "team": {"id": pilot.TEAM}},
            })
        return super().request(query, variables)

    @staticmethod
    def data(data):
        return 200, {"data": data}

    @staticmethod
    def connection(nodes):
        return {"nodes": nodes, "pageInfo": {"hasNextPage": False}}

    def issue(self):
        return {
            "id": ISSUE, "identifier": "SYMP-1", "url": "https://linear.app/example/issue/SYMP-1",
            "description": self.description, "archivedAt": None, "project": {"id": PROJECT},
            "team": {"id": "foreign" if self.foreign_issue else pilot.TEAM}, "state": {"name": self.name},
        }


def workflow(root, server, args, token_file, implementation="recoverable_fixture", extras=""):
    config = pilot.write_workflow(root, server, args)
    operator = {
        "token_file": str(token_file), "jira_project_id": "100", "viewer_id": VIEWER, "workspace_id": WORKSPACE,
        "team_id": pilot.TEAM, "project_id": PROJECT, "state_id": pilot.TODO,
    }
    front_matter = (
        f"  operator: {json.dumps(operator)}\n"
        "  internal_pilot:\n"
        f"    implementation: {implementation}\n"
        f"{extras}"
    )
    config.write_text(config.read_text().replace("  internal_pilot:\n", front_matter))
    return config


def run(args, root, server, token_file):
    fixture = server.fixture
    config = workflow(root, server, args, token_file)
    port = pilot.daemon_port()
    log = root / "daemon.log"
    cli = [str(args.binary), "operator", "--port", str(port), "--token-file", str(token_file)]
    text = root / "context.md"
    text.write_text("Keep the acceptance criteria private. Check https://example.test/slack and https://example.test/notion later.")
    feedback = root / "feedback.md"
    feedback.write_text("Verify the rollback behavior in QA.")

    def command(*parameters, error=None):
        result = subprocess.run([*cli, *parameters], capture_output=True, text=True, timeout=60)
        if error:
            assert result.returncode == 1 and error in result.stderr, result
            return
        assert result.returncode == 0, result
        return json.loads(result.stdout)

    daemon = pilot.start_daemon(args.binary, config, port, log)
    try:
        wait_for_http(port)
        assert_unauthorized(port, TOKEN)
        command("register", "https://other.example/browse/PILOT-1", error="jira_source_unconfirmed")

        fixture.foreign_viewer = True
        command("register", "PILOT-1", error="linear_scope_unconfirmed")
        fixture.foreign_viewer = False
        fixture.foreign_issue = True
        command("register", "PILOT-1", error="linear_intake_conflict")
        fixture.foreign_issue = False
        assert fixture.creation_count == 0

        registered = command("register", "pilot-1", "--body-file", str(text))
        assert registered["id"] == ISSUE and registered["jira"] == pilot.JIRA
        assert command("register", pilot.JIRA)["id"] == ISSUE and fixture.creation_count == 1

        envelope = token_file.parent / f"intake-{ISSUE}.json"
        details = json.loads(envelope.read_text())
        assert details["context"] == text.read_text()
        assert fixture.description == pilot.JIRA

        prior = details["source"]["revision"]
        details["source"]["revision"] = "outdated"
        envelope.write_text(json.dumps(details))
        command("register", pilot.JIRA, error="jira_revision_changed")
        details["source"]["revision"] = prior
        envelope.write_text(json.dumps(details))

        pilot.await_blocked(daemon, port, "human review", "Human Review")
        shown = command("status", ISSUE)
        assert shown["phase"] == "human_review" and len(shown["package"]) == 64 and shown["candidate"]
        displayed = shown["package"]
        command("approve", ISSUE, "stale-package", error="stale_operator_package")

        fixture.foreign_viewer = True
        command("approve", ISSUE, displayed, error="linear_scope_unconfirmed")
        fixture.foreign_viewer = False
        artifact = root / "workspaces" / ("pilot@" + ISSUE) / "result.txt"
        candidate = artifact.read_bytes()
        artifact.write_bytes(b"changed candidate\n")
        command("approve", ISSUE, displayed, error="review_package_unconfirmed")
        artifact.write_bytes(candidate)

        assert command("approve", ISSUE, displayed)["phase"] == "code_complete"
        assert command("approve", ISSUE, displayed)["publication_pending"]
        assert command("qa", ISSUE, displayed, "--body-file", str(feedback))["feedback_pending"]
        assert command("qa", ISSUE, displayed, "--body-file", str(feedback))["feedback_pending"]
    finally:
        pilot.stop_daemon(daemon)

    daemon = pilot.start_daemon(args.binary, config, port, log)
    try:
        wait_for_http(port)
        stored = command("status", ISSUE)
        assert stored["phase"] == "code_complete" and stored["feedback_pending"]
        assert fixture.creation_count == 1 and fixture.changes == 1
    finally:
        pilot.stop_daemon(daemon)

    print("operator pilot: scoped create reconciled after lost response; review, approval and QA survived restart")


def wait_for_http(port):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        try:
            with urlopen(f"http://127.0.0.1:{port}/api/v1/state", timeout=1):
                return
        except OSError:
            time.sleep(0.1)
    raise AssertionError("daemon HTTP endpoint did not become available")


def assert_unauthorized(port, token):
    endpoint = f"http://127.0.0.1:{port}/api/v1/operator"
    for headers in [{}, {"Authorization": f"Bearer {token}", "Origin": "https://other.example"}]:
        request = Request(endpoint, data=b'{"action":"register","reference":"PILOT-1"}',
                          headers={"Content-Type": "application/json", **headers})
        try:
            urlopen(request, timeout=3)
        except HTTPError as error:
            assert error.code == 401, error
        else:
            raise AssertionError("unauthorized request was accepted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/symphony"))
    parser.add_argument("--socket", required=True)
    parser.add_argument("--image", required=True)
    args = parser.parse_args()
    args.binary = args.binary.resolve()

    with tempfile.TemporaryDirectory(prefix="symphony-operator-") as directory:
        root = Path(directory)
        token_file = root / "token"
        token_file.write_text(TOKEN + "\n")
        token_file.chmod(0o600)
        with ThreadingHTTPServer(("127.0.0.1", 0), pilot.Handler) as server:
            server.fixture = OperatorFixture()
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                run(args, root, server, token_file)
            except Exception:
                print(pilot.daemon_logs(root / "daemon.log"))
                raise
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
