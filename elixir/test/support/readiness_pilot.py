"""Readiness and QA crash scenarios for the existing engineering daemon harness."""

import json
import sys
import threading
import time

import internal_linear_pilot as pilot
import operator_pilot as operator

READY = "11111111-1111-4111-8111-111111111118"


def configure_fixture(fixture):
    fixture.gates = dict(approvals=False, checks=False, threads=False, environment=False)
    fixture.gate_reads = 0
    fixture.ready_writes = fixture.qa_writes = fixture.withdrawals = 0
    fixture.labels = ["human", "unrelated"]
    fixture.ready_applied = threading.Event()
    fixture.release_ready = threading.Event()
    fixture.qa_applied = threading.Event()
    fixture.release_qa = threading.Event()
    fixture.withdrawn = threading.Event()
    fixture.publication_started = threading.Event()
    fixture.release_publication = threading.Event()


def respond(fixture, query, variables):
    operation = variables["operation"]
    if query.startswith("mutation"):
        if operation == "hold_publication":
            fixture.publication_started.set()
            fixture.release_publication.wait(12)
        elif operation == "project_ready":
            assert all(fixture.gates.values())
            if fixture.state_id != READY:
                fixture.name, fixture.state_id = "Ready for Test", READY
                fixture.labels = [label for label in fixture.labels if label not in ("ai", "human")]
                fixture.ready_writes += 1
                fixture.ready_applied.set()
                if fixture.ready_writes == 1:
                    fixture.release_ready.wait(12)
        elif operation == "withdraw_ready":
            if fixture.state_id == READY:
                fixture.name, fixture.state_id = "Human Review", pilot.REVIEW
                fixture.withdrawals += 1
                fixture.withdrawn.set()
        elif operation == "project_qa_changes":
            if fixture.state_id != pilot.PROGRESS:
                fixture.name, fixture.state_id = "In Progress", pilot.PROGRESS
                fixture.qa_writes += 1
                fixture.qa_applied.set()
                fixture.release_qa.wait(12)
        else:
            raise AssertionError(operation)
    if operation == "observe_readiness":
        fixture.gate_reads += 1
    return fixture.data({"gates": fixture.gates.copy(), "state": fixture.state_id, "labels": fixture.labels})


def write_runner(root, server, publisher, hold_publication=False):
    path = root / "readiness-runner"
    path.write_text(f"""#!{sys.executable}
import json, subprocess, sys, urllib.request
request = json.load(sys.stdin)
operation = request["operation"]
if operation in ("observe_pull", "mark_ready", "request_reviews", "observe_qa", "write_qa"):
    if {hold_publication!r} and operation == "observe_pull":
        payload = json.dumps(dict(query="mutation LifecycleFixture", variables=dict(operation="hold_publication"))).encode()
        headers = {{"Content-Type":"application/json", "Authorization":"fixture-token"}}
        with urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:{server.server_port}/graphql", data=payload, headers=headers), timeout=15) as response:
            response.read()
    result = subprocess.run([{str(publisher)!r}], input=json.dumps(request), text=True, capture_output=True, check=True)
    print(result.stdout, end="")
    sys.exit(0)
if operation == "observe_reviews":
    result = dict(complete=True, targets=request["targets"], events=[])
else:
    write = operation in ("project_ready", "project_qa_changes", "withdraw_ready")
    payload = json.dumps(dict(query=("mutation" if write else "query")+" LifecycleFixture", variables=dict(operation=operation))).encode()
    headers = {{"Content-Type":"application/json", "Authorization":"fixture-token"}}
    with urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:{server.server_port}/graphql", data=payload, headers=headers), timeout=15) as response:
        observed = json.load(response)["data"]
    if operation == "observe_readiness":
        result = dict(observed["gates"], complete=True, targets=request["targets"], review_refs=request["review_refs"], qa_ref=request["qa_ref"])
    else:
        state = {{{READY!r}: "ready_for_test", {pilot.REVIEW!r}: "human_review", {pilot.PROGRESS!r}: "in_progress"}}.get(observed["state"])
        cleared = operation not in ("project_ready", "observe_ready_projection") or not set(observed["labels"]).intersection(["ai", "human"])
        result = dict(id=request["id"], state=state, labels_verified=cleared)
print(json.dumps(dict(type="publication", result=result)))
""")
    path.chmod(0o700)
    return path


def await_condition(predicate, timeout=35):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(0.15)
    raise AssertionError("Readiness fixture did not reach its expected observation.")


def exercise(args, root, fixture, workflow, port, log, daemon, command, reviewed, calls):
    if args.qa_publication:
        return publication_qa(args, root, fixture, workflow, port, log, daemon, command, reviewed, calls)
    try:
        await_condition(lambda: fixture.gate_reads > 0)
        assert fixture.ready_writes == 0
        before = fixture.gate_reads
        fixture.gates.update(approvals=True, checks=True, threads=True)
        await_condition(lambda: fixture.gate_reads > before, timeout=45)
        assert fixture.ready_writes == 0, "Environment is still unconfirmed"
        fixture.gates["environment"] = True
        assert fixture.ready_applied.wait(50)
        assert fixture.labels == ["unrelated"] and fixture.ready_writes == 1
        daemon.kill()
        daemon.wait(5)
    finally:
        fixture.release_ready.set()
        pilot.stop_daemon(daemon)

    daemon = pilot.start_daemon(args.binary, workflow, port, log)
    try:
        operator.wait_for_http(port)
        pilot.await_blocked(daemon, port, "ready for test", "Ready for Test", timeout=60)
        ready = command("status", operator.ISSUE)
        assert ready["phase"] == "ready_for_test" and fixture.ready_writes == 1
        fixture.gates["checks"] = False
        assert fixture.withdrawn.wait(50)
        assert fixture.state_id == pilot.REVIEW and fixture.withdrawals == 1
        assert calls.read_text().splitlines() == ["agy", "codex", "claude", "agy"]
        fixture.gates["checks"] = True
        pilot.await_blocked(daemon, port, "ready for test", "Ready for Test", timeout=45)
        report = root / "qa-report.md"
        report.write_text("Normalize the formatting. QA reproduced the inconsistent response layout.")
        result = command("qa", operator.ISSUE, ready["package"], "--body-file", str(report))
        assert result["feedback_pending"]
        assert command("qa", operator.ISSUE, ready["package"], "--body-file", str(report))["feedback_pending"]
        assert fixture.qa_applied.wait(50)
        assert fixture.qa_writes == 1 and fixture.state_id == pilot.PROGRESS
        daemon.kill()
        daemon.wait(5)
    finally:
        fixture.release_qa.set()
        pilot.stop_daemon(daemon)
    verify_correction(args, root, fixture, workflow, port, log, command, reviewed, calls, report, 2)


def publication_qa(args, root, fixture, workflow, port, log, daemon, command, reviewed, calls):
    report = root / "qa-report.md"
    report.write_text("Normalize the formatting. QA found a problem while publication was starting.")
    try:
        assert fixture.publication_started.wait(25)
        captured = command("qa", operator.ISSUE, reviewed["package"], "--body-file", str(report))
        assert captured["phase"] == "code_complete" and captured["feedback_pending"]
        assert fixture.qa_applied.wait(35)
        assert not (root / "publication.json").exists(), "Publication continued after the owner QA report."
        assert fixture.qa_writes == 1
        daemon.kill()
        daemon.wait(5)
    finally:
        fixture.release_publication.set()
        fixture.release_qa.set()
        pilot.stop_daemon(daemon)
    verify_correction(args, root, fixture, workflow, port, log, command, reviewed, calls, report, 0)
    print("publication QA: interrupted the host publisher, resumed one QA correction after restart, and required a new review")


def verify_correction(args, root, fixture, workflow, port, log, command, reviewed, calls, report, ready_writes):
    daemon = pilot.start_daemon(args.binary, workflow, port, log)
    try:
        operator.wait_for_http(port)
        pilot.await_blocked(daemon, port, "human review", "Human Review", timeout=90)
        latest = command("status", operator.ISSUE)
        assert latest["phase"] == "human_review" and latest["package"] != reviewed["package"]
        assert latest["candidate"] != reviewed["candidate"] and latest["demo"] != reviewed["demo"]
        assert fixture.qa_writes == 1 and fixture.ready_writes == ready_writes
        command("qa", operator.ISSUE, reviewed["package"], "--body-file", str(report), error="stale_operator_package")
        assert calls.read_text().splitlines() == ["agy", "codex", "claude", "agy", "codex", "claude", "agy"]
        records = json.loads((root / "state" / "admission.json").read_text())["records"]
        assert len(records) == 1 and records[0]["status"] == "human_review"
        saved = [json.loads(path.read_text()) for path in (root / "state").glob("evidence-*.json")]
        assert any(item["kind"] == "review" and item["evidence"].get("actor") == operator.VIEWER for item in saved)
        if ready_writes:
            print("readiness: all gates, label cleanup, crash recovery, check regression withdrawal, QA replay and fresh Human Review verified")
    finally:
        pilot.stop_daemon(daemon)
