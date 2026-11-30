#!/usr/bin/env python3
"""Run registered API and UI issues through the recoverable engineering pilot."""

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path
from uuid import UUID

import internal_linear_pilot as pilot
import operator_pilot as operator

PRIVATE_CONTEXT = "private-extra-context-for-operator-only"


class EngineeringFixture(operator.OperatorFixture):
    def __init__(self, scenario, root):
        super().__init__()
        ticket = {"api": 4, "ui": 5, "scope": 7}[scenario]
        self.jira = self.description = f"{operator.JIRA_ORIGIN}/browse/PILOT-{ticket}"
        self.ledger_path = root / "state" / "admission.json"
        self.restart_after = 3 if scenario == "api" else 6
        self.progress = True

    def block_read_for_crash(self):
        if self.read_blocked.is_set() or not self.ledger_path.exists():
            return False
        return any(
            record["generation"] == self.restart_after and record["lease"] is None
            for record in json.loads(self.ledger_path.read_text())["records"]
        )


def write_stub(path, tool, calls, scenario):
    source_file = "availability.json" if scenario == "api" else "ui-config.json"
    source = pilot.API_ROUTE if scenario == "api" else {"filter_in_stock": True, "sort_by_stock": False}
    path.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "from pathlib import Path\n"
        "prompt = sys.stdin.read()\n"
        "assert 'LINEAR_API_KEY' not in os.environ\n"
        f"assert {PRIVATE_CONTEXT!r} not in prompt\n"
        f"log = Path({str(calls)!r})\n"
        "previous = log.read_text().splitlines() if log.exists() else []\n"
        f"tool = {tool!r}\n"
        "with log.open('a') as file:\n"
        "    file.write(tool + '\\n')\n"
        "if tool == 'agy':\n"
        "    result = {'summary': 'Keep the change scoped to the ticket and verify the existing acceptance checks.'}\n"
        "    if 'Direct two short' in prompt:\n"
        "        result = {'first': 'available', 'emphasis': 'body', 'hold_seconds': 4}\n"
        "    if 'Direct a silent walkthrough' in prompt:\n"
        "        result = {'viewport': 'desktop', 'hold_seconds': 4}\n"
        "    event = {'event': 'result', 'result': {'status': 'SUCCESS', 'structured_output': result}}\n"
        "elif tool == 'codex' and 'Classify the scope' in prompt:\n"
        "    assert 'The desired behavior has not been specified' in prompt\n"
        "    event = {'type': 'item.completed', 'item': {'type': 'agent_message', 'text': '{\"scope\":\"unclear\"}'}}\n"
        "elif tool == 'codex':\n"
        "    assert 'Implement this issue' in prompt and 'Keep the change scoped' in prompt\n"
        f"    assert {source_file!r} in prompt\n"
        f"    contents = {source!r}\n"
        "    if 'codex' in previous:\n"
        "        assert 'Normalize the formatting' in prompt and 'rejected_revision' in prompt\n"
        "    contents = json.dumps(contents, indent=2 if 'codex' not in previous else 4) + '\\n'\n"
        "    event = {'type': 'item.completed', 'item': {'type': 'agent_message', 'text': json.dumps({'source': contents})}}\n"
        "else:\n"
        f"    assert 'diff --git a/{source_file}' in prompt\n"
        f"    correction = {scenario == 'ui'!r} and 'claude' not in previous\n"
        "    result = {'verdict': 'changes_requested' if correction else 'approved', 'summary': "
        "'Normalize the formatting' if correction else 'The candidate meets the requirements'}\n"
        "    event = {'type': 'result', 'is_error': False, 'structured_output': result}\n"
        "print(json.dumps(event))\n"
    )
    path.chmod(0o700)


def write_demo(path, scenario):
    result = (
        {"available": "https://uploads.linear.app/fixture/available.mp4",
         "missing": "https://uploads.linear.app/fixture/missing.mp4"}
        if scenario == "api"
        else {"video": "https://uploads.linear.app/fixture/filter.mp4"}
    )
    path.write_text(
        f"#!{sys.executable}\n"
        "import json, sys\n"
        "shots = json.load(sys.stdin)\n"
        "assert 4 <= shots['hold_seconds'] <= 8\n"
        f"result = {result!r}\n"
        "result['diff_sha256'] = sys.argv[2]\n"
        "print(json.dumps({'type': 'demo', 'result': result}))\n"
    )
    path.chmod(0o700)


def run(args, scenario, root, server, case):
    fixture = server.fixture
    token = root / "token"
    token.write_text(operator.TOKEN + "\n")
    token.chmod(0o600)
    context = root / "context.md"
    context.write_text(PRIVATE_CONTEXT + " https://slack.example.test/example https://notion.example.test/example")
    binary_dir = root / "bin"
    binary_dir.mkdir()
    calls = root / "provider-calls"
    restricted_path = None
    if not args.real_providers:
        for tool in ("agy", "codex", "claude"):
            if (tool, case) != ("codex", "unavailable"):
                write_stub(binary_dir / tool, tool, calls, scenario)
        if case == "unavailable":
            erlang_bin = Path(shutil.which("escript")).resolve().parent
            restricted_path = f"{erlang_bin}:/usr/bin:/bin:/usr/sbin:/sbin"
    extras = f"    in_progress_state_id: {pilot.PROGRESS}\n"
    if scenario != "scope":
        runner = binary_dir / "record-demo"
        write_demo(runner, scenario)
        runner_key = "demo_runner" if scenario == "api" else "frontend_runner"
        extras += f"    {runner_key}: {json.dumps(str(runner))}\n"
    workflow = operator.workflow(root, server, args, token, "engineering_" + scenario, extras)
    fixture.repository = True
    port = pilot.daemon_port()
    log = root / "daemon.log"
    cli = [str(args.binary), "operator", "--port", str(port), "--token-file", str(token)]

    def command(*parameters, error=None):
        result = subprocess.run([*cli, *parameters], capture_output=True, text=True, timeout=30)
        if error:
            assert result.returncode == 1 and error in result.stderr, result
            return
        assert result.returncode == 0, result
        return json.loads(result.stdout)

    daemon = pilot.start_daemon(args.binary, workflow, port, log, path=restricted_path)
    try:
        operator.wait_for_http(port)
        command("register", "https://jira.other.test/browse/PILOT-4", error="jira_source_unconfirmed")
        registration = command("register", fixture.jira, "--body-file", str(context))
        assert registration["id"] == operator.ISSUE and registration["jira"] == fixture.jira
        wait = 360 if args.real_providers else 75
        if scenario == "scope":
            pilot.await_blocked(daemon, port, "pilot scope requires clarification", "In Progress", timeout=wait)
            [assessment] = [json.loads(path.read_text()) for path in (root / "state").glob("evidence-*.json")]
            assert assessment["kind"] == "scope_assessment" and assessment["evidence"] == {"scope": "unclear"}
        elif not args.real_providers:
            assert fixture.read_blocked.wait(wait), pilot.daemon_logs(log)
            [checkpoint] = json.loads(fixture.ledger_path.read_text())["records"]
            assert checkpoint["generation"] == fixture.restart_after and checkpoint["lease"] is None
            daemon.kill()
            daemon.wait(5)
        else:
            # Live provider timings vary. Test corrections and restart with deterministic inputs.
            fixture.release_read.set()
            pilot.await_blocked(daemon, port, "human review", "Human Review", timeout=wait)
    finally:
        fixture.release_read.set()
        pilot.stop_daemon(daemon)

    if case == "denied":
        for path in (root / "state").glob("evidence-*.json"):
            if json.loads(path.read_text())["kind"] == "plan":
                path.write_text("{}")

    daemon = pilot.start_daemon(args.binary, workflow, port, log, path=restricted_path)
    try:
        operator.wait_for_http(port)
        if case in ("denied", "unavailable"):
            reason = "pilot checkpoint unconfirmed" if case == "denied" else "pilot provider unavailable"
            pilot.await_blocked(daemon, port, reason, "In Progress", timeout=wait)
            assert calls.read_text().splitlines() == ["agy"] and fixture.changes == 0
            print(f"{case}: {reason}; Codex, Claude and publication were never invoked")
            return
        if scenario == "scope":
            pilot.await_blocked(daemon, port, "pilot parked after restart", "In Progress", timeout=wait)
            assert calls.read_text().splitlines() == ["codex"] and fixture.changes == 0
            print("unclear scope: exactly one Codex assessment; still parked after restart")
            return

        pilot.await_blocked(daemon, port, "human review", "Human Review", timeout=wait)
        reviewed = command("status", operator.ISSUE)
        assert reviewed["phase"] == "human_review" and len(reviewed["candidate"]) == 1 and len(reviewed["demo"]) == 64
        assert fixture.progress_writes == fixture.creation_count == fixture.changes == 1
        assert not fixture.unexpected, fixture.unexpected
        assert "Gemini plan:" in fixture.description and "Claude Code review:" in fixture.description
        assert "Evidence SHA-256: " + reviewed["demo"] in fixture.description
        assert PRIVATE_CONTEXT not in fixture.description
        assert ("### Bruno API demos" if scenario == "api" else "### Browser demo") in fixture.description
        assert "- [x]" in fixture.description and "Diff SHA-256:" in fixture.description
        saved = [json.loads(path.read_text()) for path in (root / "state").glob("evidence-*.json")]
        investigation = next(record["evidence"] for record in saved if record["kind"] == "investigation")
        assert len(investigation["references"]) == 2
        assert all(ref["status"] == "unverified" for ref in investigation["references"])
        if not args.real_providers:
            expected = ["agy", "codex", "claude", "agy"]
            if scenario == "ui":
                expected = ["agy", "codex", "claude", "codex", "claude", "agy"]
            assert calls.read_text().splitlines() == expected
            reviews = [entry["evidence"] for entry in saved if entry["kind"] == "review"]
            assert len({result["revision"] for result in reviews}) == (2 if scenario == "ui" else 1)
            resumed = "implementation"
            assert f"restored phase={resumed} generation={fixture.restart_after}" in pilot.daemon_logs(log)

        original = fixture.description
        fixture.description = original.split("\n", 1)[0]
        command("approve", operator.ISSUE, reviewed["package"], error="review_package_unconfirmed")
        fixture.description = original
        assert command("approve", operator.ISSUE, reviewed["package"])["phase"] == "code_complete"
    finally:
        pilot.stop_daemon(daemon)

    print(f"{scenario}: registered Jira -> In Progress -> Human Review -> Code Complete; exact diff, native checks, and evidence verified")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/symphony"))
    parser.add_argument("--socket", required=True)
    parser.add_argument("--image", required=True, help="local Python container image ID")
    parser.add_argument("--real-providers", action="store_true", help="run actual providers with synthetic prompts")
    parser.add_argument("--scenario", choices=["api", "ui", "denied", "unavailable", "scope"])
    args = parser.parse_args()
    args.binary = args.binary.resolve()
    if args.real_providers:
        assert args.scenario not in ("denied", "unavailable", "scope")
        assert all(shutil.which(tool) for tool in ("agy", "codex", "claude"))
    cases = ["api", "ui"] if args.real_providers else ["api", "ui", "denied", "unavailable", "scope"]
    if args.scenario:
        cases = [args.scenario]
    for case in cases:
        scenario = "api" if case in ("denied", "unavailable") else case
        source = {"api": "10004", "ui": "10005", "scope": "10007"}[scenario]
        identity = [operator.WORKSPACE, pilot.TEAM, operator.PROJECT, operator.JIRA_ORIGIN, source]
        digest = hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode()).digest()
        operator.ISSUE = pilot.ISSUE = str(UUID(bytes=digest[:16], version=4))
        with tempfile.TemporaryDirectory(prefix="symphony-engineering-") as directory:
            root = Path(directory)
            with ThreadingHTTPServer(("127.0.0.1", 0), pilot.Handler) as server:
                server.fixture = EngineeringFixture(scenario, root)
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    run(args, scenario, root, server, case)
                except Exception:
                    log = pilot.daemon_logs(root / "daemon.log")
                    relevant = [line for line in log.splitlines() if "Internal pilot" in line or "error:" in line]
                    print("\n".join(relevant or log.splitlines()[-12:]))
                    raise
                finally:
                    server.shutdown()
                    thread.join()


if __name__ == "__main__":
    main()
