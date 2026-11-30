#!/usr/bin/env python3
"""Drive the Symphony escript against a local simulation of Linear GraphQL."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.request import urlopen


ISSUE = "11111111-1111-4111-8111-111111111111"
TODO = "22222222-2222-4222-8222-222222222222"
REVIEW = "33333333-3333-4333-8333-333333333333"
TEAM = "44444444-4444-4444-8444-444444444444"
PROGRESS = "66666666-6666-4666-8666-666666666666"
PROJECT = "symphony-synthetic"
JIRA = "https://jira.fixture.test/browse/PILOT-1"
CODEX_JIRA = "https://jira.fixture.test/browse/PILOT-2"
MULTI_JIRA = "https://jira.fixture.test/browse/PILOT-3"
API_JIRA = "https://jira.fixture.test/browse/PILOT-4"
API_ROUTE = {"route": {
    "method": "GET", "path": "/api/items/{sku}/availability",
    "fields": ["sku", "on_hand", "reserved", "available"], "not_found": "item_not_found",
}}
PLAN = "Trim surrounding horizontal whitespace and preserve ASCII normalization."
REVIEW_SUMMARY = "The revision matches all three acceptance criteria."
VERSION_NORMALIZER = (
    "y/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/\n"
    "s/^[[:blank:]]*//\n"
    "s/[[:blank:]]*$//\n"
)
ACKNOWLEDGEMENT = "--i-understand-that-this-will-be-running-without-the-usual-guardrails"


class LinearFixture:
    def __init__(self, mode):
        self.lock = threading.Lock()
        self.reads = 0
        self.changes = 0
        self.name = "Todo"
        self.state_id = TODO
        self.mode = mode
        self.queue = mode in ("queue", "queue-crash", "queue-retry", "queue-start-unconfirmed", "queue-inline-restart")
        self.progress = self.queue and mode != "queue"
        self.api = self.queue or mode in ("api", "api-demo-failed")
        self.multi = self.api or mode in ("multi", "multi-rejected")
        self.repository = self.multi or mode in ("codex", "codex-invalid")
        self.jira = API_JIRA if self.api else MULTI_JIRA if self.multi else CODEX_JIRA if self.repository else JIRA
        self.description = self.jira
        if mode == "normal":
            self.description = f"[{JIRA}](<{JIRA}>)"
        self.unexpected = []
        self.read_blocked = threading.Event()
        self.release_read = threading.Event()
        self.queue_polled = threading.Event()
        self.queue_add = threading.Event()
        self.ledger_path = None
        self.review_read_failed = False
        self.progress_read_failed = False
        self.progress_writes = 0
        self.progress_observed = False
        self.staged = 0

    def request(self, query, variables):
        with self.lock:
            if self.queue and "query SymphonyLinearPoll" in query and variables["projectSlug"] == PROJECT:
                self.queue_polled.set()
                candidates = [self.queue_node("55555555-5555-4555-8555-555555555555", "2025-12-30T00:00:00Z")]
                if self.queue_add.is_set() and self.state_id == TODO:
                    candidates.append(self.queue_node(ISSUE, "2026-01-02T00:00:00Z"))
                return 200, {"data": {"issues": {"nodes": candidates, "pageInfo": {"hasNextPage": False}}}}
            read_variables = {"id": ISSUE, "project": PROJECT, "review": REVIEW}
            if self.progress:
                read_variables["progress"] = PROGRESS
            if "query SymphonyPilotIssue" in query and variables == read_variables:
                self.reads += 1
                if self.mode == "queue-retry" and self.state_id == PROGRESS and not self.progress_read_failed:
                    self.progress_read_failed = True
                    return 503, {"errors": [{"message": "In Progress observation temporarily unavailable"}]}
                if self.mode == "queue-retry" and self.state_id == REVIEW and not self.review_read_failed:
                    self.review_read_failed = True
                    return 503, {"errors": [{"message": "Review observation temporarily unavailable"}]}
                if self.block_read_for_crash():
                    self.read_blocked.set()
                    self.release_read.wait(15)
                if self.mode == "edited" and self.reads >= 2:
                    title = "Edited during the pilot"
                else:
                    title = "Synthetic Symphony pilot"

                data = {
                    "issues": {"nodes": [{
                        "id": ISSUE,
                        "identifier": "SYMP-1",
                        "title": title,
                        "description": self.description,
                        "url": "https://linear.example.test/issue/SYMP-1",
                        "archivedAt": None,
                        "team": {"id": TEAM},
                        "state": {"id": self.state_id, "name": self.name},
                    }]},
                    "workflowState": {"id": REVIEW, "name": "Human Review", "team": {"id": TEAM}},
                }
                if self.progress:
                    data["progress"] = {"id": PROGRESS, "name": "In Progress", "type": "started", "team": {"id": TEAM}}
                    self.progress_observed |= self.state_id == PROGRESS
                return 200, {"data": data}

            if self.progress and "mutation SymphonyPilotInProgress" in query and variables == {"id": ISSUE, "stateId": PROGRESS}:
                assert self.state_id == TODO
                self.progress_writes += 1
                if self.mode == "queue-start-unconfirmed":
                    return 503, {"errors": [{"message": "In Progress write not applied"}]}
                self.name, self.state_id = "In Progress", PROGRESS
                if self.mode == "queue-retry":
                    return 503, {"errors": [{"message": "In Progress acknowledgement lost after applying mutation"}]}
                return 200, {"data": {"issueUpdate": {
                    "success": True, "issue": {"id": ISSUE, "state": {"id": PROGRESS, "name": "In Progress"}},
                }}}

            expected = {"id": ISSUE, "stateId": REVIEW}
            if self.mode == "queue-inline-restart" and "mutation SymphonyPilotStageReview" in query:
                assert self.state_id == PROGRESS and self.staged == 0
                description = variables["description"]
                assert "![Available stock in Bruno]" in description and "![Unknown SKU in Bruno]" in description
                self.description = (description.replace("![", "[").replace("- [x]", "- [X]")
                                    .replace("**Offline checks passed (4/4)**\n", "**Offline checks passed (4/4)**\n\n"))
                self.staged += 1
                return 503, {"errors": [{"message": "Lost acknowledgement after staging native videos"}]}
            if self.repository and self.mode != "queue-inline-restart":
                description = variables.get("description", "")
                if (description.startswith(self.jira) and "### Symphony pilot evidence" in description
                        and "Offline checks passed (4/4)" in description):
                    expected["description"] = description
            if "mutation SymphonyPilotHumanReview" in query and variables == expected:
                if self.progress:
                    assert self.state_id == PROGRESS and self.progress_observed
                if self.mode == "queue-inline-restart":
                    assert self.staged == 1
                self.changes += 1
                if self.mode == "lost-ack-active":
                    return 503, {"errors": [{"message": "Mock acknowledgement lost without applying mutation"}]}
                self.name, self.state_id = "Human Review", REVIEW
                self.description = variables.get("description", self.description)
                if self.mode == "lost-ack-applied":
                    return 503, {"errors": [{"message": "Mock acknowledgement lost after applying mutation"}]}
                return 200, {"data": {"issueUpdate": {
                    "success": True,
                    "issue": {"id": ISSUE, "state": {"id": REVIEW, "name": "Human Review"}},
                }}}

            self.unexpected.append(query.splitlines()[0])
            return 400, {"errors": [{"message": "Unexpected query or scope"}]}

    def queue_node(self, issue, created):
        return {"id": issue, "identifier": "SYMP-1", "title": "Synthetic Symphony pilot",
                "description": self.jira, "state": {"name": "Todo"}, "createdAt": created,
                "url": "https://linear.example.test/issue/SYMP-1", "inverseRelations": {"nodes": []}}

    def block_read_for_crash(self):
        if self.mode == "crash":
            return self.reads == 2
        if self.mode == "queue-inline-restart":
            return self.staged == 1 and not self.read_blocked.is_set()
        if self.mode not in ("queue-crash", "recoverable-restart") or self.read_blocked.is_set():
            return False
        if not self.ledger_path.exists():
            return False
        records = json.loads(self.ledger_path.read_text())["records"]
        if self.mode == "recoverable-restart":
            return any(record["generation"] == 2 and record["lease"] is None for record in records)
        return any((record["lease"] or {}).get("process_identity") for record in records)


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/graphql" or self.headers.get("Authorization") != "fixture-token":
            self.send_error(403)
            return
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        status, body = self.server.fixture.request(request["query"], request["variables"])
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except BrokenPipeError:
            pass

    def log_message(self, *_args):
        pass


def daemon_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def write_workflow(root, server, args):
    workspace = root / "workspaces"
    journal = root / "state"
    workspace.mkdir()
    journal.mkdir(mode=0o700)
    implementation = ""
    if server.fixture.mode == "recoverable-restart":
        implementation = "    implementation: recoverable_fixture\n"
    if server.fixture.repository:
        mode = "api_demo" if server.fixture.api else "multi_agent" if server.fixture.multi else "codex"
        implementation = f"    implementation: {mode}\n"
    image = args.image
    if server.fixture.api:
        implementation += f"    demo_runner: {json.dumps(str(root / 'bin' / 'bruno-demo'))}\n"
        image = args.api_image
    scope = f'    issue_id: "{ISSUE}"\n'
    if server.fixture.queue:
        implementation = f'''    implementation: queue
    demo_runner: {json.dumps(str(root / 'bin' / 'bruno-demo'))}
    frontend_runner: {json.dumps(str(root / 'bin' / 'bruno-demo'))}
    queue_since: "2026-01-01T00:00:00Z"
'''
        if server.fixture.progress:
            implementation += f'    in_progress_state_id: "{PROGRESS}"\n'
        if server.fixture.mode == "queue-inline-restart":
            implementation += "    inline_demos: true\n"
        scope = ""
    workflow = root / "WORKFLOW.md"
    workflow.write_text(f"""---
tracker:
  kind: linear
  endpoint: http://127.0.0.1:{server.server_port}/graphql
  api_key: fixture-token
  project_slug: {PROJECT}
  active_states: [Todo]
  terminal_states: [Done, Canceled]
polling:
  interval_ms: 200
workspace:
  root: {json.dumps(str(workspace))}
agent:
  internal_pilot:
{implementation}{scope}    human_review_state_id: "{REVIEW}"
    state_directory: {json.dumps(str(journal))}
    docker_socket: {json.dumps(args.socket)}
    image: {json.dumps(image)}
observability:
  dashboard_enabled: false
---
Synthetic internal pilot.
""")
    return workflow


def start_daemon(binary, workflow, port, log, path=None):
    env = {**os.environ, "ERL_FLAGS": "+S 4:4 +SDcpu 2 +SDio 2", "LINEAR_API_KEY": "must-not-reach-provider"}
    local_bin = workflow.parent / "bin"
    if local_bin.is_dir():
        env["PATH"] = os.pathsep.join([str(local_bin), path or env["PATH"]])
    with log.open("a") as output:
        return subprocess.Popen(
            [str(binary), ACKNOWLEDGEMENT, "--port", str(port), "--logs-root", str(log.parent / "logs"), str(workflow)],
            cwd=workflow.parent,
            stdout=output,
            stderr=subprocess.STDOUT,
            env=env,
        )


def stop_daemon(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def await_blocked(daemon, port, reasons, state, timeout=25):
    if isinstance(reasons, str):
        reasons = (reasons,)
    deadline = time.monotonic() + timeout
    snapshot = {}
    while time.monotonic() < deadline and daemon.poll() is None:
        try:
            with urlopen(f"http://127.0.0.1:{port}/api/v1/state", timeout=2) as response:
                snapshot = json.load(response)
        except OSError:
            pass
        for entry in snapshot.get("blocked", []):
            if entry["issue_id"] == ISSUE and entry["state"] == state and entry["error"] in reasons:
                assert snapshot["counts"]["running"] == 0, snapshot
                return entry
        time.sleep(0.12)
    raise AssertionError(f"daemon did not publish expected state {state!r}/{reasons!r}: {snapshot}")


def daemon_logs(log):
    rotated = sorted((log.parent / "logs" / "log").glob("symphony.log.[0-9]*"))
    return "\n".join(path.read_text(errors="replace") for path in [log, *rotated] if path.exists())


def run_case(args, mode):
    with tempfile.TemporaryDirectory(prefix="symphony-linear-pilot-") as temporary:
        root = Path(temporary)
        log = root / "daemon.log"
        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            server.fixture = LinearFixture(mode)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                verify = {"crash": verify_crash, "queue-crash": verify_crash, "queue": verify_queue,
                          "recoverable-restart": verify_checkpoint_restart,
                          "queue-inline-restart": verify_inline_restart,
                          "queue-retry": verify_queue, "queue-start-unconfirmed": verify_unconfirmed_start}.get(mode, verify_case)
                verify(args, mode, root, server, log)
            except Exception:
                if log.exists():
                    print(daemon_logs(log))
                raise
            finally:
                server.shutdown()
                thread.join()


def verify_case(args, mode, root, server, log):
    workflow = write_workflow(root, server, args)
    if server.fixture.repository:
        write_provider_stubs(root, mode)
    port = daemon_port()
    reason, state, mutations, generation = {
        "normal": ("human review", "Human Review", 1, 4),
        "codex": ("human review", "Human Review", 1, 3),
        "codex-invalid": ("codex pilot invalid proposal", "Todo", 0, 1),
        "multi": ("human review", "Human Review", 1, 4),
        "multi-rejected": ("claude pilot changes requested", "Todo", 0, 3),
        "api": ("human review", "Human Review", 1, 4),
        "api-demo-failed": ("pilot bruno demo failed", "Todo", 0, 4),
        "lost-ack-applied": ("human review", "Human Review", 1, 4),
        "lost-ack-active": ("pilot review transition unconfirmed", "Todo", 1, 4),
        "edited": (("pilot worker settlement blocked", "pilot issue changed"), "Todo", 0, 1),
    }[mode]
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        blocked = await_blocked(daemon, port, reason, state)
    finally:
        stop_daemon(daemon)

    ledger = json.loads((root / "state" / "admission.json").read_text())
    [record] = ledger["records"]
    expected_disposition = {"Human Review": "human_review", "Todo": "review_pending"}[state]
    parked = mode in ("edited", "codex-invalid", "multi-rejected")
    if parked:
        expected_disposition = "parked"
    assert record["status"] == expected_disposition and record["generation"] == generation and record["lease"] is None, record

    workspace = root / "workspaces" / ("pilot@" + ISSUE)
    if generation == 4 and not server.fixture.repository:
        assert (workspace / "result.txt").read_text() == "fixture-response\n"
    daemon_output = daemon_logs(log)
    expected_key = server.fixture.jira.rsplit("/", 1)[1]
    assert f"read simulated Jira requirements key={expected_key}" in daemon_output, daemon_output
    assert daemon_output.count("started phase=") == generation
    if mode in ("codex", "multi"):
        assert "received bounded Codex proposal" in daemon_output, daemon_output
        assert (workspace / "normalize.sed").read_text() == VERSION_NORMALIZER
        diff = subprocess.check_output(["git", "diff", "--no-ext-diff", "--no-textconv", "HEAD"], cwd=workspace)
        assert diff.decode().rstrip() in server.fixture.description
        revision = hashlib.sha256(diff).hexdigest()
        assert f"Diff SHA-256: {revision}" in server.fixture.description
        if mode == "multi":
            assert f"Gemini plan: `{PLAN}`" in server.fixture.description
            assert f"Gemini plan SHA-256: {hashlib.sha256(PLAN.encode()).hexdigest()}" in server.fixture.description
            assert f"Claude Code review: `{REVIEW_SUMMARY}`" in server.fixture.description
            assert f"Claude Code approved diff SHA-256: {revision}" in server.fixture.description
    elif mode == "codex-invalid":
        assert (workspace / "normalize.sed").read_text() == VERSION_NORMALIZER.splitlines(keepends=True)[0]
        assert not (workspace / "artifact.log").exists()
    elif server.fixture.api:
        assert json.loads((workspace / "availability.json").read_text()) == API_ROUTE
        assert daemon_output.count("provider=gemini phase=demo client=bruno") == 1
        if mode == "api":
            assert "### Bruno API demos" in server.fixture.description
            assert "https://uploads.linear.app/fixture/available.mp4" in server.fixture.description
            assert "https://uploads.linear.app/fixture/missing.mp4" in server.fixture.description
            assert "curl -i http://127.0.0.1:8767/api/items/NOTEBOOK-01/availability" in server.fixture.description

    restarted = start_daemon(args.binary, workflow, port, log)
    try:
        after_restart = "pilot parked after restart" if parked else reason
        if mode == "api-demo-failed":
            after_restart = "pilot review transition unconfirmed"
        await_blocked(restarted, port, after_restart, state)
    finally:
        stop_daemon(restarted)

    assert not server.fixture.unexpected, server.fixture.unexpected
    assert server.fixture.changes == mutations, server.fixture.changes
    assert daemon_logs(log).count("started phase=") == generation
    print(f"{mode}: SYMP-1 -> {blocked['state']} ({blocked['error']}); "
          f"{generation} phase starts, {mutations} mutation request(s), durable across restart")
    if mode == "normal":
        for line in daemon_output.splitlines():
            if "Internal pilot" in line:
                print(line)


def write_provider_stubs(root, mode):
    binary_dir = root / "bin"
    binary_dir.mkdir()
    api = mode.startswith(("api", "queue"))
    source = VERSION_NORMALIZER + "w artifact.log\n" if mode == "codex-invalid" else VERSION_NORMALIZER
    if api:
        source = json.dumps(API_ROUTE, indent=2) + "\n"
    codex_result = {"type": "item.completed", "item": {
        "type": "agent_message", "text": json.dumps({"source": source}),
    }}
    multi = api or mode.startswith("multi")
    write_provider_stub(binary_dir / "codex", PLAN if multi else "Acceptance criteria:", codex_result)
    if multi:
        plan_result = {"event": "result", "result": {
            "status": "SUCCESS", "structured_output": {"summary": PLAN},
        }}
        if api:
            write_api_stubs(binary_dir, plan_result, mode)
        else:
            write_provider_stub(binary_dir / "agy", "Plan a change", plan_result)
        verdict = "changes_requested" if mode == "multi-rejected" else "approved"
        file = "availability.json" if api else "normalize.sed"
        write_provider_stub(binary_dir / "claude", f"diff --git a/{file} b/{file}", {
            "type": "result", "is_error": False, "structured_output": {"verdict": verdict, "summary": REVIEW_SUMMARY},
        })


def write_api_stubs(binary_dir, plan_result, mode):
    demo_result = {"event": "result", "result": {"status": "SUCCESS", "structured_output": {
        "first": "missing", "emphasis": "body", "hold_seconds": 5,
    }}}
    first_invalid_plan = ""
    if mode == "queue-retry":
        marker = shlex.quote(str(binary_dir / "invalid-plan-observed"))
        invalid = {"event": "result", "result": {"status": "SUCCESS", "structured_output": {"summary": ""}}}
        first_invalid_plan = f"""  if [ ! -f {marker} ]; then
    touch {marker}
    printf '%s\\n' {shlex.quote(json.dumps(invalid))}
    exit 0
  fi
"""
    agy = binary_dir / "agy"
    agy.write_text(f"""#!/bin/sh
set -eu
test -z "${{LINEAR_API_KEY-}}"
if grep -Fq 'actual Bruno API client'; then
  printf '%s\\n' {shlex.quote(json.dumps(demo_result))}
else
{first_invalid_plan}  printf '%s\\n' {shlex.quote(json.dumps(plan_result))}
fi
""")
    agy.chmod(0o700)
    outcome = "exit 7" if mode == "api-demo-failed" else r'''printf '{"type":"demo","result":{"diff_sha256":"%s","available":"https://uploads.linear.app/fixture/available.mp4","missing":"https://uploads.linear.app/fixture/missing.mp4"}}\n' "$2"'''
    demo = binary_dir / "bruno-demo"
    demo.write_text(f"""#!/bin/sh
set -eu
test -z "${{LINEAR_API_KEY-}}"
test -f "$1/availability.json"
grep -Fq '"first":"missing"'
{outcome}
""")
    demo.chmod(0o700)


def write_provider_stub(path, expected_prompt, result):
    path.write_text(f"""#!/bin/sh
set -eu
test -z "${{LINEAR_API_KEY-}}"
test ! -e normalize.sed
grep -Fq {shlex.quote(expected_prompt)}
printf '%s\\n' {shlex.quote(json.dumps(result))}
""")
    path.chmod(0o700)


def verify_crash(args, mode, root, server, log):
    workflow = write_workflow(root, server, args)
    if server.fixture.queue:
        write_provider_stubs(root, mode)
    ledger = root / "state" / "admission.json"
    server.fixture.ledger_path = ledger
    port = daemon_port()
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        if server.fixture.queue:
            assert server.fixture.queue_polled.wait(12)
            server.fixture.queue_add.set()
        assert server.fixture.read_blocked.wait(20), daemon_logs(log)
        if server.fixture.progress:
            assert server.fixture.progress_observed and server.fixture.progress_writes == 1
        [record] = json.loads(ledger.read_text())["records"]
        assert record["lease"]["process_identity"].startswith("docker:"), record
        daemon.kill()
        daemon.wait(5)
    finally:
        server.fixture.release_read.set()
        stop_daemon(daemon)

    server.fixture.queue_polled.clear()
    restarted = start_daemon(args.binary, workflow, port, log)
    try:
        if server.fixture.queue:
            assert server.fixture.queue_polled.wait(12)
            time.sleep(0.6)
            assert daemon_logs(log).count("started phase=") == 1
        else:
            await_blocked(restarted, port, "pilot parked after restart", "Todo")
    finally:
        stop_daemon(restarted)

    [record] = json.loads(ledger.read_text())["records"]
    assert record["status"] == "parked" and record["generation"] == 1 and record["lease"] is None, record
    assert server.fixture.changes == 0
    assert not server.fixture.unexpected, server.fixture.unexpected
    print(f"{mode}: attached worker drained after BEAM restart; generation 1 parked, no review transition")


def verify_checkpoint_restart(args, mode, root, server, log):
    fixture = server.fixture
    workflow = write_workflow(root, server, args)
    fixture.ledger_path = root / "state" / "admission.json"
    port = daemon_port()
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        assert fixture.read_blocked.wait(20), daemon_logs(log)
        [record] = json.loads(fixture.ledger_path.read_text())["records"]
        assert record["generation"] == 2 and record["lease"] is None and record.get("checkpoint")
        daemon.kill()
        daemon.wait(5)
    finally:
        fixture.release_read.set()
        stop_daemon(daemon)

    restarted = start_daemon(args.binary, workflow, port, log)
    try:
        await_blocked(restarted, port, "human review", "Human Review")
    finally:
        stop_daemon(restarted)

    [record] = json.loads(fixture.ledger_path.read_text())["records"]
    assert record["generation"] == 7 and record["status"] == "human_review" and record["lease"] is None
    output = daemon_logs(log)
    assert "restored phase=planning generation=2" in output, output
    for phase in ("understanding", "investigation", "planning", "implementation", "validation", "review", "demo"):
        assert output.count(f"started phase={phase} ") == 1, output
    assert fixture.changes == 1 and not fixture.unexpected
    print(f"{mode}: resumed planning after restart, verified native check, and reached Human Review once")


def verify_queue(args, mode, root, server, log):
    fixture = server.fixture
    workflow = write_workflow(root, server, args)
    write_provider_stubs(root, mode)
    port = daemon_port()
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        assert fixture.queue_polled.wait(12)
        fixture.queue_add.set()
        if mode == "queue-retry":
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                with urlopen(f"http://127.0.0.1:{port}/api/v1/state", timeout=2) as response:
                    snapshot = json.load(response)
                if snapshot["retrying"]:
                    [retry] = snapshot["retrying"]
                    assert retry["issue_id"] == ISSUE and retry["attempt"] == 1, retry
                    assert retry["due_at"] > snapshot["generated_at"], retry
                    assert fixture.state_id == PROGRESS and fixture.progress_observed
                    break
                time.sleep(0.1)
            else:
                raise AssertionError("The failed planner did not expose a retry for the original ticket")
        await_blocked(daemon, port, "human review", "Human Review", timeout=45)
        assert "### Bruno API demos" in fixture.description
        if mode == "queue-retry":
            assert fixture.progress_read_failed and fixture.review_read_failed
            logs = daemon_logs(log)
            assert logs.count("started authenticated provider=gemini phase=planning") == 2
            assert logs.count("started authenticated provider=gemini phase=demo") == 1
    finally:
        stop_daemon(daemon)
    ledger = json.loads((root / "state" / "admission.json").read_text())
    [record] = ledger["records"]
    assert record["issue_id"] == ISSUE and record["status"] == "human_review" and record["generation"] == 4

    fixture.queue_polled.clear()
    fixture.name, fixture.state_id = "Todo", TODO
    restarted = start_daemon(args.binary, workflow, port, log)
    try:
        assert fixture.queue_polled.wait(12)
        time.sleep(0.7)
        assert fixture.changes == 1 and not fixture.unexpected, fixture.unexpected
        assert fixture.progress_writes == int(fixture.progress)
        assert daemon_logs(log).count("started phase=") == 4
    finally:
        stop_daemon(restarted)
    print("queue: admitted a new Todo issue after startup, skipped pre-cutover work and did not replay after restart")


def verify_unconfirmed_start(args, mode, root, server, log):
    fixture = server.fixture
    workflow = write_workflow(root, server, args)
    write_provider_stubs(root, mode)
    port = daemon_port()
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        assert fixture.queue_polled.wait(12)
        fixture.queue_add.set()
        await_blocked(daemon, port, "pilot start transition unconfirmed", "Todo")
        ledger = root / "state" / "admission.json"
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            [record] = json.loads(ledger.read_text())["records"]
            if record["status"] == "parked":
                break
            time.sleep(0.2)
        else:
            raise AssertionError("The unconfirmed start did not park after its observation window")
        assert record["generation"] == 0 and record["lease"] is None, record
        assert fixture.progress_writes == 1 and fixture.changes == 0
        assert "started authenticated provider=" not in daemon_logs(log)
        assert not fixture.unexpected, fixture.unexpected
    finally:
        stop_daemon(daemon)
    print("queue-start-unconfirmed: observed without a second write and parked before launching any agent")


def verify_inline_restart(args, mode, root, server, log):
    fixture = server.fixture
    workflow = write_workflow(root, server, args)
    write_provider_stubs(root, mode)
    port = daemon_port()
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        assert fixture.queue_polled.wait(12)
        fixture.queue_add.set()
        assert fixture.read_blocked.wait(50), daemon_logs(log)
        assert fixture.staged == 1 and fixture.state_id == PROGRESS and fixture.changes == 0
        daemon.kill()
        daemon.wait(5)
    finally:
        fixture.release_read.set()
        stop_daemon(daemon)
    daemon = start_daemon(args.binary, workflow, port, log)
    try:
        await_blocked(daemon, port, "human review", "Human Review", timeout=30)
        assert fixture.staged == fixture.changes == 1 and not fixture.unexpected
    finally:
        stop_daemon(daemon)
    print("queue-inline-restart: confirmed the staged videos and promoted after restart without another upload.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/symphony"))
    parser.add_argument("--socket", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--api-image", help="Optional pinned Python image for the API demo cases")
    parser.add_argument("--case", help="Run one named scenario")
    args = parser.parse_args()
    args.binary = args.binary.resolve()
    if args.case:
        run_case(args, args.case)
        return
    for mode in ("normal", "codex", "codex-invalid", "multi", "multi-rejected", "lost-ack-applied", "lost-ack-active",
                 "edited", "crash", "recoverable-restart"):
        run_case(args, mode)
    if args.api_image:
        for mode in ("api", "api-demo-failed", "queue", "queue-crash", "queue-retry", "queue-start-unconfirmed", "queue-inline-restart"):
            run_case(args, mode)


if __name__ == "__main__":
    main()
