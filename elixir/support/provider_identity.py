#!/usr/bin/env python3
"""Observe the signed-in provider account as an opaque, data-free identity key.

Usage: provider_identity.py codex|claude|gemini

The probe never receives task data, never sends prompts or model requests, and
never changes saved settings, onboarding state or the active login. It prints
exactly one JSON line of the form
{"type": "profile_identity", "result": {"version": 1, "provider": ...,
"account_key": ..., "observed_at_ms": ..., "expires_at_ms": ...}}.

account_key = sha256(provider NUL normalized_email NUL tenant), where tenant is
the Codex account type, the Claude organization id NUL API provider, or
"google" for Gemini. Failures print one generic line to stderr and exit
nonzero; provider output, stderr and credentials are never echoed.
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shlex
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
from contextlib import contextmanager

PROVIDERS = ("codex", "claude", "gemini")
KEPT_ENVIRONMENT = ("CODEX_HOME", "HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "TMPDIR", "USER")
TTL_MS = 120_000
TIMEOUTS = {"codex": 20.0, "claude": 60.0, "gemini": 90.0}
MAX_OUTPUT = 1 << 20
HOOK_FILE = "identity.json"
INSTALLATION_WORKSPACE = next(
    (str(path) for path in Path(__file__).resolve().parents if (path / ".git").exists()),
    str(Path(__file__).resolve().parent))
EMAIL = re.compile(r"[^@\s]{1,64}@[^@\s]{1,255}")
CONTROL = re.compile(r"[\x00-\x1f\x7f]")


class Unverified(ValueError):
    """The provider did not confirm a signed-in identity."""


def environment(source):
    """Keep only the variables that HeadlessAgent.isolated preserves."""
    return {name: source[name] for name in KEPT_ENVIRONMENT if name in source}


def text(value, limit=512):
    if not isinstance(value, str) or not value or len(value) > limit or CONTROL.search(value) or value.strip() != value:
        raise Unverified("unverified")
    return value


def normalize_email(value):
    if not isinstance(value, str):
        raise Unverified("unverified")
    email = unicodedata.normalize("NFC", value.strip()).lower()
    if CONTROL.search(email) or not EMAIL.fullmatch(email):
        raise Unverified("unverified")
    return email


def account_key(provider, email, tenant):
    if provider not in PROVIDERS:
        raise Unverified("unverified")
    material = "\0".join((provider, normalize_email(email), tenant))
    return hashlib.sha256(material.encode("utf-8")).hexdigest()


def identity_document(provider, email, tenant, now_ms):
    return {"type": "profile_identity", "result": {
        "version": 1, "provider": provider, "account_key": account_key(provider, email, tenant),
        "observed_at_ms": now_ms, "expires_at_ms": now_ms + TTL_MS}}


def codex_account(result):
    """Return (email, tenant) from an account/read result."""
    account = result.get("account") if isinstance(result, dict) else None
    if not isinstance(account, dict):
        raise Unverified("unverified")
    kind = text(account.get("type"), 64)
    plan = account.get("planType")
    if plan is not None:
        text(plan, 64)
    return normalize_email(account.get("email")), kind


def claude_account(payload):
    """Return (email, tenant) from `claude auth status` JSON."""
    if not isinstance(payload, dict) or payload.get("loggedIn") is not True:
        raise Unverified("unverified")
    tenant = text(payload.get("orgId"), 128) + "\0" + text(payload.get("apiProvider"), 64)
    return normalize_email(payload.get("email")), tenant


def hook_email(payload):
    """Extract only the signed-in email from a status-line payload."""
    if not isinstance(payload, dict):
        raise Unverified("unverified")
    candidates = [payload.get("email")]
    for section in ("account", "user"):
        if isinstance(payload.get(section), dict):
            candidates.append(payload[section].get("email"))
    emails = {normalize_email(value) for value in candidates if value is not None}
    if len(emails) != 1:
        raise Unverified("unverified")
    return emails.pop()


@contextmanager
def spawned(command, env, cwd, **streams):
    """Run a command in its own process group and always kill and reap that group."""
    process = subprocess.Popen(command, env=env, cwd=cwd, start_new_session=True, close_fds=True, **streams)
    try:
        yield process
    finally:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        for stream in (process.stdin, process.stdout, process.stderr):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        process.wait(timeout=5)


def remaining(deadline):
    left = deadline - time.monotonic()
    if left <= 0:
        raise Unverified("timeout")
    return left


def read_lines(fd, deadline):
    """Yield newline-delimited records from fd until the deadline."""
    buffer = b""
    while True:
        while b"\n" in buffer:
            line, buffer = buffer.split(b"\n", 1)
            yield line
        ready, _, _ = select.select([fd], [], [], remaining(deadline))
        if not ready:
            raise Unverified("timeout")
        chunk = os.read(fd, 65536)
        if not chunk:
            raise Unverified("closed")
        buffer += chunk
        if len(buffer) > MAX_OUTPUT:
            raise Unverified("oversized")


def rpc_result(lines, request_id):
    for line in lines:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if isinstance(message, dict) and message.get("id") == request_id and "method" not in message:
            if "error" in message or not isinstance(message.get("result"), dict):
                raise Unverified("unverified")
            return message["result"]
    raise Unverified("closed")


def observe_codex(env, scratch, deadline):
    command = ["codex", "app-server", "--listen", "stdio://"]
    with spawned(command, env, scratch, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                 stderr=subprocess.DEVNULL) as process:
        lines = read_lines(process.stdout.fileno(), deadline)

        def send(message):
            try:
                process.stdin.write((json.dumps(message) + "\n").encode("utf-8"))
                process.stdin.flush()
            except OSError as error:
                raise Unverified("closed") from error

        send({"method": "initialize", "id": 1, "params": {"clientInfo": {
            "name": "symphony-identity", "title": "Symphony Identity Probe", "version": "0.1.0"}}})
        rpc_result(lines, 1)
        send({"method": "initialized", "params": {}})
        send({"method": "account/read", "id": 2, "params": {"refreshToken": False}})
        return codex_account(rpc_result(lines, 2))


def observe_claude(env, scratch, deadline):
    with spawned(["claude", "auth", "status"], env, scratch, stdin=subprocess.DEVNULL,
                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        fd, output = process.stdout.fileno(), b""
        while True:
            ready, _, _ = select.select([fd], [], [], remaining(deadline))
            if not ready:
                raise Unverified("timeout")
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            output += chunk
            if len(output) > MAX_OUTPUT:
                raise Unverified("oversized")
        if process.wait(timeout=remaining(deadline)) != 0:
            raise Unverified("unverified")
    try:
        payload = json.loads(output)
    except ValueError as error:
        raise Unverified("unverified") from error
    return claude_account(payload)


def private_directory(path):
    info = os.lstat(path)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise Unverified("unverified")


def read_hook_file(path):
    """Read the email written by this script's status hook, or None if absent."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
                or info.st_mode & 0o077 or info.st_size > 4096):
            raise Unverified("unverified")
        raw = handle.read(4097)
    try:
        payload = json.loads(raw)
    except ValueError:
        return None
    if not isinstance(payload, dict) or set(payload) != {"email"}:
        raise Unverified("unverified")
    return normalize_email(payload["email"])


def attach_terminal():
    """Child-side setup: make the PTY on stdin the controlling terminal."""
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def observe_gemini(env, scratch, deadline):
    private_directory(scratch)
    hook_path = os.path.join(scratch, HOOK_FILE)
    settings_path = os.path.join(scratch, "settings.json")
    hook = " ".join(shlex.quote(part) for part in
                    (sys.executable, "-I", os.path.abspath(__file__), "--status-hook", hook_path))
    descriptor = os.open(settings_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        json.dump({"statusLine": {"type": "command", "command": hook}, "agentMode": "plan"}, handle)
    master, slave = os.openpty()
    try:
        fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        # Interactive status requires an already trusted installation directory.
        # Never accept a trust prompt or persist a new trust entry in a probe.
        with spawned(["agy", "--settings", settings_path], env, INSTALLATION_WORKSPACE, stdin=slave, stdout=slave,
                     stderr=slave, preexec_fn=attach_terminal) as process:
            os.close(slave)
            slave = None
            while True:
                exited = process.poll() is not None
                email = read_hook_file(hook_path)
                if email is not None:
                    return email, "google"
                if exited:
                    raise Unverified("closed")
                ready, _, _ = select.select([master], [], [], min(0.2, remaining(deadline)))
                if ready:
                    try:
                        os.read(master, 65536)  # Drain and discard terminal output.
                    except OSError:
                        pass
    finally:
        os.close(master)
        if slave is not None:
            os.close(slave)


def status_hook(path, stream):
    """Status-line hook mode: persist only the email, privately and once."""
    try:
        if not os.path.isabs(path) or os.path.basename(path) != HOOK_FILE:
            return
        private_directory(os.path.dirname(path))
        email = hook_email(json.loads(stream.read(MAX_OUTPUT)))
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(descriptor, "w") as handle:
            json.dump({"email": email}, handle)
    except (OSError, ValueError):
        return


OBSERVERS = {"codex": observe_codex, "claude": observe_claude, "gemini": observe_gemini}


def observe(provider, source_environment, clock=time.time):
    if provider not in PROVIDERS:
        raise Unverified("unverified")
    env = environment(source_environment)
    with tempfile.TemporaryDirectory(prefix="symphony-identity-") as scratch:
        os.chmod(scratch, 0o700)
        email, tenant = OBSERVERS[provider](env, scratch, time.monotonic() + TIMEOUTS[provider])
    return identity_document(provider, email, tenant, int(clock() * 1000))


def main(argv):
    if len(argv) == 3 and argv[1] == "--status-hook":
        status_hook(argv[2], sys.stdin.buffer)
        return
    if len(argv) != 2:
        raise Unverified("unverified")
    document = observe(argv[1], os.environ)
    sys.stdout.write(json.dumps(document, separators=(",", ":")) + "\n")
    sys.stdout.flush()


if __name__ == "__main__":
    try:
        main(sys.argv)
    except Exception:  # Never surface provider payloads or tracebacks.
        sys.exit("Provider identity could not be verified.")
