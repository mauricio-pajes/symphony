#!/usr/bin/env python3
"""Verify Code Complete on a real daemon with synthetic GitHub and Jira effects."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer

import internal_linear_pilot as pilot
import operator_pilot as operator


def workspace_runner(root):
    path = root / "publisher"
    ledger = root / "remote.json"
    path.write_text(f"""#!{sys.executable}
import json, os, sys, time
from pathlib import Path
request = json.load(sys.stdin)
assert "LINEAR_API_KEY" not in os.environ
operations = Path({str(ledger)!r})
state = json.loads(operations.read_text()) if operations.exists() else []
action = request["operation"]
result = {{}}
if action == "observe_pull":
    target = request["target"]
    result = dict(target, state="open", draft="mark_ready" not in state, ref="synthetic-pr-1",
                  required=["alice"], satisfied=["alice"] if "request_reviews" in state else [])
elif action == "observe_qa":
    result = (dict(status="verified", intent=request["id"], ref="synthetic-jira-comment-1")
              if "write_qa" in state else dict(status="missing"))
else:
    assert action not in state and action in ("mark_ready", "request_reviews", "write_qa")
    state.append(action)
    with operations.open("w") as file:
        json.dump(state, file)
        file.flush()
        os.fsync(file.fileno())
    if action == "write_qa":
        time.sleep(8)
    sys.exit(1)
print(json.dumps(dict(type="publication", result=result)))
""")
    path.chmod(0o700)
    return path, ledger


def run(args, root, server, token):
    path, ledger = workspace_runner(root)
    workflow = operator.workflow(root, server, args, token, extras=f"    publication_runner: {json.dumps(str(path))}\n")
    port = pilot.daemon_port()
    log = root / "daemon.log"
    cli = [str(args.binary), "operator", "--port", str(port), "--token-file", str(token)]

    def command(*parameters):
        result = subprocess.run([*cli, *parameters], capture_output=True, text=True, check=True, timeout=20)
        return json.loads(result.stdout)

    daemon = pilot.start_daemon(args.binary, workflow, port, log)
    try:
        operator.wait_for_http(port)
        issue = command("register", "PILOT-1")
        assert issue["id"] == operator.ISSUE
        pilot.await_blocked(daemon, port, "human review", "Human Review", timeout=45)
        shown = command("status", operator.ISSUE)
        assert shown["phase"] == "human_review" and not ledger.exists()
        approved = command("approve", operator.ISSUE, shown["package"])
        assert approved["phase"] == "code_complete"
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline:
            if ledger.exists() and "write_qa" in ledger.read_text():
                break
            time.sleep(.1)
        else:
            raise AssertionError("The approved publication did not reach the Jira write.")
        daemon.kill()
        daemon.wait(5)
    finally:
        pilot.stop_daemon(daemon)

    daemon = pilot.start_daemon(args.binary, workflow, port, log)
    try:
        operator.wait_for_http(port)
        pilot.await_blocked(daemon, port, "review monitoring", "Human Review", timeout=35)
        assert command("status", operator.ISSUE)["phase"] == "review_monitoring"
        assert command("approve", operator.ISSUE, shown["package"])["phase"] == "review_monitoring"
        assert json.loads(ledger.read_text()) == ["mark_ready", "request_reviews", "write_qa"]
        assert len(list((root / "state").glob("publication-*.qa"))) == 1
    finally:
        pilot.stop_daemon(daemon)
    print("Code Complete: owner approval, lost acknowledgements, restart, and one write per effect verified.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("bin/symphony"))
    parser.add_argument("--socket", required=True)
    parser.add_argument("--image", required=True)
    args = parser.parse_args()
    args.binary = args.binary.resolve()

    with tempfile.TemporaryDirectory(prefix="symphony-publication-") as directory:
        root = Path(directory)
        token = root / "token"
        token.write_text(operator.TOKEN + "\n")
        token.chmod(0o600)
        with ThreadingHTTPServer(("127.0.0.1", 0), pilot.Handler) as server:
            server.fixture = operator.OperatorFixture()
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                run(args, root, server, token)
            except Exception:
                contents = pilot.daemon_logs(root / "daemon.log")
                print("\n".join(line for line in contents.splitlines() if "Internal pilot" in line or "error:" in line))
                raise
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
