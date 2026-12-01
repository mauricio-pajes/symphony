#!/usr/bin/env python3
"""Provider identity probe regressions using fake provider executables only.

PATH is restricted to a per-test directory of fake `codex`, `claude` and `agy`
programs, so no installed or authenticated provider can be reached.
"""

import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import provider_identity as probe  # noqa: E402

SCRIPT = str(Path(__file__).resolve().parent / "provider_identity.py")
SECRET = "secret-token-do-not-print"

FAKE_CODEX = r'''
import json, os, sys
record, mode = RECORD, MODE
seen = []

def save():
    with open(record, "w") as handle:
        json.dump({"argv": sys.argv[1:], "env": sorted(os.environ), "seen": seen, "cwd": os.getcwd()}, handle)

def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()

save()
if mode == "garbage":
    sys.stdout.write("not json\n")
    sys.exit(0)
if mode == "hang":
    pid = os.fork()
    if pid == 0:
        os.execv("/bin/sleep", ["sleep", "60"])
    with open(record + ".child", "w") as handle:
        handle.write(str(pid))
    while True:
        sys.stdin.readline()
while True:
    line = sys.stdin.readline()
    if not line:
        break
    message = json.loads(line)
    seen.append({"method": message.get("method"), "params": message.get("params")})
    save()
    if message.get("method") == "initialize":
        send({"method": "noise", "params": {}})
        send({"id": 1, "result": {"userAgent": "fake"}})
    elif message.get("method") == "account/read":
        send({"method": "account/updated", "params": {}})
        if mode == "error":
            send({"id": 2, "error": {"code": -1, "message": "SECRET"}})
        else:
            send({"id": 2, "result": ACCOUNTS[mode]})
'''

CODEX_ACCOUNTS = {
    "chatgpt": {"account": {"type": "chatgpt", "email": " Dev@Example.COM ", "planType": "plus"},
                "requiresOpenaiAuth": True, "accessToken": "SECRET"},
    "apikey": {"account": {"type": "apiKey"}, "requiresOpenaiAuth": True},
    "none": {"account": None, "requiresOpenaiAuth": True},
    "bad_email": {"account": {"type": "chatgpt", "email": "no-at-sign", "planType": "plus"}},
}

FAKE_CLAUDE = r'''
import json, os, sys
with open(RECORD, "w") as handle:
    json.dump({"argv": sys.argv[1:], "env": sorted(os.environ)}, handle)
mode = MODE
if mode == "malformed":
    sys.stdout.write("{not json SECRET")
elif mode == "nonzero":
    sys.stdout.write(json.dumps(PAYLOADS["valid"]))
    sys.exit(1)
else:
    sys.stdout.write(json.dumps(PAYLOADS[mode]))
'''

CLAUDE_PAYLOADS = {
    "valid": {"loggedIn": True, "authMethod": "claude.ai", "apiProvider": "firstParty",
              "email": "Owner@Example.com", "orgId": "org-123", "subscriptionType": "max"},
    "logged_out": {"loggedIn": False, "email": "owner@example.com", "orgId": "org-123", "apiProvider": "firstParty"},
    "no_email": {"loggedIn": True, "orgId": "org-123", "apiProvider": "firstParty"},
    "no_org": {"loggedIn": True, "email": "owner@example.com", "apiProvider": "firstParty"},
    "string_true": {"loggedIn": "true", "email": "owner@example.com", "orgId": "org-123", "apiProvider": "firstParty"},
}

FAKE_AGY = r'''
import json, os, subprocess, sys, time
argv = sys.argv[1:]
settings = json.load(open(argv[1]))
with open(RECORD, "w") as handle:
    json.dump({"argv": argv, "env": sorted(os.environ), "tty": os.isatty(0) and os.isatty(1),
               "settings": settings, "cwd": os.getcwd()}, handle)
command = settings["statusLine"]["command"]
subprocess.run(command, shell=True, input=json.dumps(PAYLOAD).encode(), stdout=subprocess.DEVNULL)
time.sleep(60)
'''


class FakeProviders:
    def __init__(self, root):
        self.root = Path(root)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.home = self.root / "home"
        self.home.mkdir()

    def install(self, name, body, **constants):
        record = str(self.root / f"{name}.json")
        header = f"#!{sys.executable}\nRECORD = {record!r}\n"
        header += "".join(f"{key} = {value!r}\n" for key, value in constants.items())
        path = self.bin / name
        path.write_text(header + body.replace("SECRET", SECRET))
        path.chmod(0o755)
        return record

    def environment(self):
        return {"PATH": str(self.bin), "HOME": str(self.home), "LANG": "C.UTF-8", "USER": "tester",
                "OPENAI_API_KEY": SECRET, "ANTHROPIC_API_KEY": SECRET, "GITHUB_TOKEN": SECRET}


def read_record(path):
    with open(path) as handle:
        return json.load(handle)


class ProviderTestCase(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.mkdtemp(prefix="identity-test-")
        self.addCleanup(shutil.rmtree, self.directory, True)
        self.fakes = FakeProviders(self.directory)

    def assert_sanitized(self, record):
        names = set(read_record(record)["env"])
        self.assertTrue({"PATH", "HOME", "LANG", "USER"}.issubset(names))
        self.assertFalse({"OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GITHUB_TOKEN"} & names)

    def run_script(self, provider):
        return subprocess.run([sys.executable, "-I", SCRIPT, provider], env=self.fakes.environment(),
                              capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)


class PureTest(unittest.TestCase):
    def test_environment_keeps_exactly_the_isolated_variables(self):
        source = {name: "x" for name in probe.KEPT_ENVIRONMENT}
        source.update(OPENAI_API_KEY=SECRET, CLAUDE_CODE_OAUTH_TOKEN=SECRET, GEMINI_API_KEY=SECRET)
        self.assertEqual(probe.environment(source), {name: "x" for name in probe.KEPT_ENVIRONMENT})
        self.assertEqual(sorted(probe.KEPT_ENVIRONMENT),
                         ["CODEX_HOME", "HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "TMPDIR", "USER"])

    def test_account_key_is_a_deterministic_hash_of_normalized_identity(self):
        expected = hashlib.sha256(b"codex\0dev@example.com\0chatgpt").hexdigest()
        self.assertEqual(probe.account_key("codex", " Dev@Example.COM ", "chatgpt"), expected)
        self.assertNotEqual(probe.account_key("claude", "dev@example.com", "chatgpt"), expected)
        self.assertNotEqual(probe.account_key("codex", "dev@example.com", "apiKey"), expected)
        for invalid in ("", "no-at", "two@@example.com", "a b@example.com", None, 7):
            with self.assertRaises(probe.Unverified):
                probe.normalize_email(invalid)
        with self.assertRaises(probe.Unverified):
            probe.account_key("other", "dev@example.com", "tenant")

    def test_identity_document_has_exact_shape_and_sixty_second_ttl(self):
        document = probe.identity_document("gemini", "a@example.com", "google", 1_000)
        self.assertEqual(document["type"], "profile_identity")
        self.assertEqual(set(document["result"]),
                         {"version", "provider", "account_key", "observed_at_ms", "expires_at_ms"})
        self.assertEqual(document["result"]["expires_at_ms"] - document["result"]["observed_at_ms"], 120_000)
        self.assertNotIn("a@example.com", json.dumps(document))

    def test_parsers_reject_unverified_and_incomplete_accounts(self):
        self.assertEqual(probe.codex_account(CODEX_ACCOUNTS["chatgpt"]), ("dev@example.com", "chatgpt"))
        for result in (CODEX_ACCOUNTS["apikey"], CODEX_ACCOUNTS["none"], CODEX_ACCOUNTS["bad_email"], [], None,
                       {"account": {"type": "", "email": "a@example.com"}},
                       {"account": {"type": "chatgpt", "email": "a@example.com", "planType": 3}}):
            with self.assertRaises(probe.Unverified):
                probe.codex_account(result)
        self.assertEqual(probe.claude_account(CLAUDE_PAYLOADS["valid"]), ("owner@example.com", "org-123\0firstParty"))
        for name in ("logged_out", "no_email", "no_org", "string_true"):
            with self.assertRaises(probe.Unverified):
                probe.claude_account(CLAUDE_PAYLOADS[name])

    def test_status_hook_takes_only_one_consistent_email(self):
        self.assertEqual(probe.hook_email({"account": {"email": "G@Example.com", "token": SECRET}}), "g@example.com")
        for payload in ({}, {"token": SECRET}, {"email": "a@example.com", "user": {"email": "b@example.com"}}, []):
            with self.assertRaises(probe.Unverified):
                probe.hook_email(payload)

    def test_status_hook_writes_a_private_email_only_file(self):
        with tempfile.TemporaryDirectory() as directory:
            os.chmod(directory, 0o700)
            path = os.path.join(directory, probe.HOOK_FILE)
            payload = json.dumps({"email": "G@Example.com", "oauth": {"access_token": SECRET}}).encode()
            probe.status_hook(path, io.BytesIO(payload))
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            self.assertEqual(read_record(path), {"email": "g@example.com"})
            self.assertEqual(probe.read_hook_file(path), "g@example.com")
            # A second refresh must not overwrite the first observation.
            probe.status_hook(path, io.BytesIO(json.dumps({"email": "other@example.com"}).encode()))
            self.assertEqual(read_record(path), {"email": "g@example.com"})

    def test_status_hook_refuses_shared_directories_and_other_names(self):
        with tempfile.TemporaryDirectory() as directory:
            os.chmod(directory, 0o755)
            path = os.path.join(directory, probe.HOOK_FILE)
            probe.status_hook(path, io.BytesIO(b'{"email": "a@example.com"}'))
            self.assertFalse(os.path.exists(path))
            os.chmod(directory, 0o700)
            other = os.path.join(directory, "other.json")
            probe.status_hook(other, io.BytesIO(b'{"email": "a@example.com"}'))
            self.assertFalse(os.path.exists(other))


class CodexTest(ProviderTestCase):
    def install(self, mode):
        return self.fakes.install("codex", FAKE_CODEX, MODE=mode, ACCOUNTS=CODEX_ACCOUNTS)

    def test_reads_the_account_over_app_server_without_refreshing_tokens(self):
        record = self.install("chatgpt")
        before = int(time.time() * 1000)
        document = probe.observe("codex", self.fakes.environment())
        result = document["result"]
        self.assertEqual(result["account_key"], probe.account_key("codex", "dev@example.com", "chatgpt"))
        self.assertEqual(result["provider"], "codex")
        self.assertGreaterEqual(result["observed_at_ms"], before)
        observed = read_record(record)
        self.assertEqual(observed["argv"], ["app-server", "--listen", "stdio://"])
        self.assertEqual([item["method"] for item in observed["seen"]], ["initialize", "initialized", "account/read"])
        self.assertEqual(observed["seen"][2]["params"], {"refreshToken": False})
        self.assert_sanitized(record)

    def test_rejects_api_key_logged_out_errors_and_garbage(self):
        for mode in ("apikey", "none", "bad_email", "error", "garbage"):
            with self.subTest(mode=mode):
                self.install(mode)
                with self.assertRaises(probe.Unverified):
                    probe.observe("codex", self.fakes.environment())

    def test_timeout_kills_the_whole_process_group(self):
        record = self.install("hang")
        with patch.dict(probe.TIMEOUTS, {"codex": 5.0}):
            with self.assertRaises(probe.Unverified):
                probe.observe("codex", self.fakes.environment())
        child = int(Path(record + ".child").read_text())
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            self.fail("The provider process group survived the probe.")

    def test_script_prints_one_line_and_hides_failures(self):
        self.install("chatgpt")
        done = self.run_script("codex")
        self.assertEqual(done.returncode, 0)
        lines = done.stdout.splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["type"], "profile_identity")
        self.assertNotIn("example.com", done.stdout.lower())
        self.install("error")
        failed = self.run_script("codex")
        self.assertNotEqual(failed.returncode, 0)
        self.assertEqual(failed.stdout, "")
        self.assertNotIn(SECRET, failed.stderr)
        self.assertEqual(failed.stderr.strip(), "Provider identity could not be verified.")

    def test_missing_executable_and_unknown_provider_fail_generically(self):
        for provider in ("codex", "openai", ""):
            done = self.run_script(provider)
            self.assertNotEqual(done.returncode, 0)
            self.assertEqual(done.stdout, "")
            self.assertEqual(done.stderr.strip(), "Provider identity could not be verified.")


class ClaudeTest(ProviderTestCase):
    def install(self, mode):
        return self.fakes.install("claude", FAKE_CLAUDE, MODE=mode, PAYLOADS=CLAUDE_PAYLOADS)

    def test_reads_auth_status_json(self):
        record = self.install("valid")
        result = probe.observe("claude", self.fakes.environment())["result"]
        self.assertEqual(result["account_key"],
                         probe.account_key("claude", "owner@example.com", "org-123\0firstParty"))
        self.assertEqual(read_record(record)["argv"], ["auth", "status"])
        self.assert_sanitized(record)

    def test_rejects_unverified_status(self):
        for mode in ("logged_out", "no_email", "no_org", "string_true", "malformed", "nonzero"):
            with self.subTest(mode=mode):
                self.install(mode)
                with self.assertRaises(probe.Unverified):
                    probe.observe("claude", self.fakes.environment())

    def test_failure_output_never_echoes_the_payload(self):
        self.install("malformed")
        done = self.run_script("claude")
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn(SECRET, done.stdout + done.stderr)


class GeminiTest(ProviderTestCase):
    def install(self, payload):
        return self.fakes.install("agy", FAKE_AGY, PAYLOAD=payload)

    def test_status_line_hook_observes_email_under_a_pty(self):
        record = self.install({"email": "G@Example.com", "oauth": {"access_token": SECRET}})
        started = time.monotonic()
        result = probe.observe("gemini", self.fakes.environment())["result"]
        self.assertLess(time.monotonic() - started, probe.TIMEOUTS["gemini"] + 5)
        self.assertEqual(result["account_key"], probe.account_key("gemini", "g@example.com", "google"))
        observed = read_record(record)
        self.assertTrue(observed["tty"])
        self.assertEqual(observed["argv"][0], "--settings")
        self.assertEqual(set(observed["settings"]), {"statusLine", "agentMode"})
        self.assertEqual(observed["settings"]["agentMode"], "plan")
        self.assertEqual(Path(observed["cwd"]).resolve(), Path(probe.INSTALLATION_WORKSPACE).resolve())
        self.assertIn("--status-hook", observed["settings"]["statusLine"]["command"])
        self.assertFalse(os.path.exists(observed["argv"][1]))
        self.assert_sanitized(record)
        self.assertFalse((self.fakes.home / ".gemini").exists())
        self.assertFalse((self.fakes.home / ".codex").exists())
        self.assertFalse((self.fakes.home / ".claude").exists())

    def test_missing_email_times_out_unverified(self):
        self.install({"oauth": {"access_token": SECRET}})
        with patch.dict(probe.TIMEOUTS, {"gemini": 1.5}):
            with self.assertRaises(probe.Unverified):
                probe.observe("gemini", self.fakes.environment())


if __name__ == "__main__":
    unittest.main()
