#!/usr/bin/env python3
"""Record a deterministic Hoppscotch demo of a local API candidate and attach it to Linear.

Usage: native_api_demo.py /absolute/private/profile.json [verify]

Capture mode reads {"run", "demo_plan", "workspace"} from stdin and prints exactly
{"revision", "video_url", "video_sha256", "client", "request_links"}. Verify mode reads
{"run", "workspace", "receipt"} and prints {"verified": true, "application_logs": "..."}. Neither mode changes the
tracker stage; Elixir owns stage changes, readback and Human Review.

Trust boundaries:
* The model chooses only the order of configured scenario IDs and a 4..8 second hold.
  No model text becomes a command, URL, path or code.
* Every request targets http://127.0.0.1:PORT with the fixed method, path and synthetic
  body from the owner-private profile. The operator's runtime executable owns fixtures and
  disposable services and is stopped with SIGTERM before any Linear credential is read.
* The Linear key comes from the operator's existing client module. It is passed only to
  linear_video and the module's own graphql function and is never stored or printed.
* Evidence (takes, final frames, contact sheets, runtime log excerpts, manifest) stays in
  the owner-private evidence directory outside the workspace.
"""

from contextlib import contextmanager
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit
from uuid import NAMESPACE_URL, UUID, uuid5

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import linear_video  # noqa: E402

CLIENT = "hoppscotch"
MAX_SCENARIOS = 3
MAX_INPUT = 1 << 16
MAX_BODY = 4096
MIN_TAKE_SECONDS = 10.0
MAX_TAKE_SECONDS = 45.0
PRE_ROLL_SECONDS = 1.2
PREPARE_SECONDS = 90
ACTION_SECONDS = 45
RUNTIME_READY_SECONDS = 240
RUNTIME_STOP_SECONDS = 90
VIDEO_NAME = "demo.mp4"
METHODS = ("POST", "PUT", "PATCH")
KEPT_ENVIRONMENT = ("HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "TMPDIR", "USER")
PUBLIC_HOSTS = ("hoppscotch.io", "hoppscotch.com", "hopp.sh")
ATTACHMENT_NAMESPACE = uuid5(NAMESPACE_URL, "https://symphony.invalid/native-api-demo/attachment")

CONTROL = re.compile(r"[\x00-\x1f\x7f]")
SCENARIO_ID = re.compile(r"[a-z][a-z0-9_-]{0,31}")
API_ORIGIN = re.compile(r"http://127\.0\.0\.1:([1-9][0-9]{3,4})")
API_PATH = re.compile(r"(?:/[A-Za-z0-9._~-]+)+")
SHARE_PATH = re.compile(r"/r/[A-Za-z0-9_-]{4,64}")
GIT_OBJECT = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
SHA256 = re.compile(r"[0-9a-f]{64}")
RUN_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:@-]{0,127}")
SENSITIVE_KEY = re.compile(
    r"(?i)(authorization|proxy[-_]?authorization|cookie|set[-_]?cookie|password|passwd|secret|client[-_]?secret"
    r"|api[-_]?key|access[-_]?token|refresh[-_]?token|id[-_]?token|bearer|private[-_]?key)")

CONFIG_REQUIRED = {"origin", "request_name", "api_origin", "scenarios", "runtime", "evidence_directory",
                   "linear_client", "recorder_source"}
CONFIG_OPTIONAL = {"allow_sanitized_share", "request_links"}
SCENARIO_FIELDS = {"method", "path", "body", "expected_status", "expected_markers"}
RECEIPT_FIELDS = {"revision", "video_url", "video_sha256", "client", "request_links"}
GIT = ("git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false")

ATTACHMENT_QUERY = """query SymphonyDemoAttachment($id: ID!) {
  attachments(first: 1, filter: {id: {eq: $id}}) {
    nodes { id url title issue { id } }
  }
}"""


class DemoError(ValueError):
    """A fail-closed condition whose message is safe to show to the operator."""


def pause(seconds):
    time.sleep(seconds)


# ---------------------------------------------------------------------------
# Validation


def exact_keys(value, required, optional=(), label="input"):
    if not isinstance(value, dict) or not set(required) <= set(value) or set(value) - set(required) - set(optional):
        raise DemoError(f"The {label} has missing or unknown fields.")
    return value


def text(value, limit, label):
    if (not isinstance(value, str) or not value or len(value) > limit or CONTROL.search(value)
            or value.strip() != value):
        raise DemoError(f"The {label} is invalid.")
    return value


def hoppscotch_origin(value):
    try:
        parts = urlsplit(value) if isinstance(value, str) else None
        port = parts.port if parts else None
    except ValueError:
        parts = None
    if (not parts or parts.scheme != "https" or not parts.hostname or parts.username or parts.password
            or parts.path or parts.query or parts.fragment or port == 443
            or value != f"https://{parts.netloc}" or parts.netloc != parts.netloc.lower()):
        raise DemoError("The Hoppscotch origin must be an exact https://host[:port] origin.")
    host = parts.hostname
    if any(host == public or host.endswith("." + public) for public in PUBLIC_HOSTS):
        raise DemoError("Public Hoppscotch endpoints are not allowed; use the self-hosted origin.")
    return value


def loopback_origin(value):
    match = API_ORIGIN.fullmatch(value) if isinstance(value, str) else None
    if not match or not 1024 <= int(match.group(1)) <= 65535:
        raise DemoError("The API origin must be exactly http://127.0.0.1:PORT.")
    return value


def share_link(value, origin):
    try:
        parts = urlsplit(value) if isinstance(value, str) else None
    except ValueError:
        parts = None
    if (not parts or parts.scheme != "https" or parts.username or parts.password or parts.query
            or parts.fragment or f"https://{parts.netloc}" != origin or not SHARE_PATH.fullmatch(parts.path)
            or value != origin + parts.path):
        raise DemoError("A request link is not a share link on the configured Hoppscotch origin.")
    return value


def has_sensitive_key(document):
    if isinstance(document, dict):
        return any(SENSITIVE_KEY.search(str(key)) or has_sensitive_key(value) for key, value in document.items())
    if isinstance(document, list):
        return any(has_sensitive_key(item) for item in document)
    return False


def request_body(value):
    if isinstance(value, (dict, list)):
        document = value
        body = json.dumps(value, separators=(",", ":"), ensure_ascii=False)
    elif isinstance(value, str):
        try:
            document = json.loads(value)
        except ValueError:
            raise DemoError("A string scenario body must contain JSON.") from None
        body = value
    else:
        raise DemoError("The scenario body must be JSON.")
    if (not isinstance(document, (dict, list)) or not body or len(body.encode()) > MAX_BODY
            or CONTROL.search(body) or "'" in body):
        raise DemoError("The scenario body must be single-line JSON without single quotes.")
    if has_sensitive_key(document):
        raise DemoError("The scenario body must not carry credential fields.")
    return body


def validate_scenario(identifier, raw, api_origin):
    if not isinstance(identifier, str) or not SCENARIO_ID.fullmatch(identifier):
        raise DemoError("A scenario ID is invalid.")
    exact_keys(raw, SCENARIO_FIELDS, label="scenario")
    if raw["method"] not in METHODS:
        raise DemoError("A scenario method is not allowed.")
    path = raw["path"]
    if not isinstance(path, str) or len(path) > 200 or not API_PATH.fullmatch(path) or any(
            part in {".", ".."} for part in path.split("/")):
        raise DemoError("A scenario path must be a fixed absolute path without query or traversal.")
    body = request_body(raw["body"])
    status = raw["expected_status"]
    if type(status) is not int or not 100 <= status <= 599:
        raise DemoError("A scenario expected_status is invalid.")
    markers = raw["expected_markers"]
    if not isinstance(markers, list) or not 1 <= len(markers) <= 4 or len(set(map(str, markers))) != len(markers):
        raise DemoError("A scenario needs one to four distinct expected_markers.")
    url = api_origin + path
    for marker in markers:
        text(marker, 80, "expected marker")
        # A marker must be provable only from the response, never from the request itself.
        if marker.lower() in body.lower() or marker.lower() in url.lower():
            raise DemoError("Response markers must not appear in the request.")
    return {"id": identifier, "method": raw["method"], "path": path, "url": url, "body": body,
            "expected_status": status, "expected_markers": list(markers)}


def absolute_path(value, label):
    if not isinstance(value, str) or not os.path.isabs(value) or os.path.realpath(value) != value:
        raise DemoError(f"The {label} must be an absolute canonical path.")
    return value


def owned_file(value, label, executable=False, suffix=None, name=None):
    path = absolute_path(value, label)
    try:
        info = os.lstat(path)
    except OSError:
        raise DemoError(f"The {label} does not exist.") from None
    if (not stat.S_ISREG(info.st_mode) or info.st_uid not in (os.getuid(), 0) or info.st_mode & 0o022
            or (executable and not os.access(path, os.X_OK)) or (suffix and not path.endswith(suffix))
            or (name and os.path.basename(path) != name)):
        raise DemoError(f"The {label} must be a protected file owned by the operator.")
    return path


def private_directory(value, label="evidence directory"):
    path = absolute_path(str(value), label)
    try:
        info = os.lstat(path)
    except OSError:
        raise DemoError(f"The {label} does not exist.") from None
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise DemoError(f"The {label} must be an owner-private directory.")
    return path


def private_file(value, label):
    path = absolute_path(str(value), label)
    try:
        info, parent = os.lstat(path), os.lstat(os.path.dirname(path))
    except OSError:
        raise DemoError(f"The {label} does not exist.") from None
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077 or info.st_nlink != 1
            or parent.st_uid != os.getuid() or parent.st_mode & 0o077):
        raise DemoError(f"The {label} must be owner-private.")
    return path


def validate_config(raw):
    exact_keys(raw, CONFIG_REQUIRED, CONFIG_OPTIONAL, "demo_config")
    origin = hoppscotch_origin(raw["origin"])
    api_origin = loopback_origin(raw["api_origin"])
    scenarios = raw["scenarios"]
    if not isinstance(scenarios, dict) or not 1 <= len(scenarios) <= MAX_SCENARIOS:
        raise DemoError(f"Configure one to {MAX_SCENARIOS} scenarios.")
    share = raw.get("allow_sanitized_share", False)
    links = raw.get("request_links", [])
    if type(share) is not bool:
        raise DemoError("allow_sanitized_share must be a boolean.")
    if not isinstance(links, list) or len(links) > 3 or len(set(map(str, links))) != len(links):
        raise DemoError("request_links must list at most three distinct links.")
    return {
        "origin": origin,
        "request_name": text(raw["request_name"], 120, "request name"),
        "api_origin": api_origin,
        "scenarios": {key: validate_scenario(key, value, api_origin) for key, value in scenarios.items()},
        "runtime": owned_file(raw["runtime"], "runtime", executable=True),
        "evidence_directory": private_directory(raw["evidence_directory"]),
        "linear_client": owned_file(raw["linear_client"], "Linear client module", suffix=".py"),
        "recorder_source": owned_file(raw["recorder_source"], "recorder source", name="Record.swift"),
        "allow_sanitized_share": share,
        "request_links": [share_link(link, origin) for link in links],
    }


def validate_plan(raw, scenarios):
    exact_keys(raw, {"scenarios", "hold_seconds"}, label="demo plan")
    chosen, hold = raw["scenarios"], raw["hold_seconds"]
    if (not isinstance(chosen, list) or not all(isinstance(item, str) for item in chosen)
            or len(chosen) > MAX_SCENARIOS or len(set(chosen)) != len(chosen) or set(chosen) != set(scenarios)):
        raise DemoError("The demo plan must order every configured scenario exactly once.")
    if type(hold) is not int or not 4 <= hold <= 8:
        raise DemoError("The demo plan hold_seconds must be an integer from 4 to 8.")
    return {"scenarios": list(chosen), "hold_seconds": hold}


def validate_run(raw, repository):
    exact_keys(raw, {"run_id", "issue_id", "artifact"}, label="run")
    if not isinstance(raw["run_id"], str) or not RUN_ID.fullmatch(raw["run_id"]):
        raise DemoError("The run ID is invalid.")
    try:
        canonical = str(UUID(raw["issue_id"])) == raw["issue_id"]
    except (TypeError, ValueError, AttributeError):
        canonical = False
    if not canonical:
        raise DemoError("The issue ID must be a canonical UUID.")
    artifact = exact_keys(raw["artifact"], {"revision", "heads"}, label="artifact")
    heads = artifact["heads"]
    if (not isinstance(artifact["revision"], str) or not GIT_OBJECT.fullmatch(artifact["revision"])
            or not isinstance(heads, dict) or not 1 <= len(heads) <= 16):
        raise DemoError("The artifact binding is invalid.")
    for name, commits in heads.items():
        text(name, 200, "artifact repository")
        exact_keys(commits, {"base", "head"}, label="artifact head")
        if not all(isinstance(commits[key], str) and GIT_OBJECT.fullmatch(commits[key]) for key in ("base", "head")):
            raise DemoError("The artifact heads are invalid.")
    if repository not in heads:
        raise DemoError("The artifact does not bind the configured repository.")
    return raw


def validate_workspace(value, config):
    path = absolute_path(value, "workspace")
    if not os.path.isdir(path):
        raise DemoError("The workspace does not exist.")
    workspace = Path(path)
    for label in ("evidence_directory", "runtime", "linear_client", "recorder_source"):
        other = Path(config[label])
        if other == workspace or other.is_relative_to(workspace) or workspace.is_relative_to(other):
            raise DemoError(f"The {label.replace('_', ' ')} must stay outside the workspace.")
    if HERE.is_relative_to(workspace):
        raise DemoError("The demo helpers must stay outside the workspace.")
    return path


def validate_receipt(raw, origin):
    exact_keys(raw, RECEIPT_FIELDS, label="receipt")
    if (raw["client"] != CLIENT or not isinstance(raw["video_url"], str)
            or not linear_video.ASSET_URL.fullmatch(raw["video_url"])
            or not isinstance(raw["video_sha256"], str) or not SHA256.fullmatch(raw["video_sha256"])
            or not isinstance(raw["request_links"], list)):
        raise DemoError("The demo receipt is invalid.")
    for link in raw["request_links"]:
        share_link(link, origin)
    return raw


def validate_input(payload, config, repository, mode):
    fields = {"run", "demo_plan", "workspace"} if mode == "capture" else {"run", "workspace", "receipt"}
    exact_keys(payload, fields, label=f"{mode} input")
    request = {"run": validate_run(payload["run"], repository),
               "workspace": validate_workspace(payload["workspace"], config)}
    if mode == "capture":
        request["demo_plan"] = validate_plan(payload["demo_plan"], config["scenarios"])
    else:
        request["receipt"] = validate_receipt(payload["receipt"], config["origin"])
        if request["receipt"]["revision"] != request["run"]["artifact"]["revision"]:
            raise DemoError("The demo receipt belongs to another artifact revision.")
    return request


def load_profile(path):
    checked = private_file(path, "profile")
    try:
        profile = json.loads(Path(checked).read_text())
    except ValueError:
        raise DemoError("The profile is not valid JSON.") from None
    if not isinstance(profile, dict):
        raise DemoError("The profile must be a JSON object.")
    return profile


# ---------------------------------------------------------------------------
# Processes


def clean_environment():
    return {name: os.environ[name] for name in KEPT_ENVIRONMENT if name in os.environ}


def run_command(*args, cwd=None, timeout=60, input=None, explain=False):
    command = [str(arg) for arg in args]
    name = Path(command[0]).name
    try:
        done = subprocess.run(command, cwd=cwd, input=input, capture_output=True, timeout=timeout,
                              env=clean_environment(), check=False, start_new_session=True)
    except (OSError, subprocess.SubprocessError):
        raise DemoError(f"{name} could not complete.") from None
    if done.returncode != 0:
        detail = ""
        if explain:
            message = done.stderr.decode(errors="replace").strip().splitlines()
            detail = f": {message[-1][:300]}" if message else ""
        raise DemoError(f"{name} failed{detail}.")
    return done.stdout


def terminate_group(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        process.wait(5)
    except subprocess.TimeoutExpired:
        pass


@contextmanager
def spawned(command, **streams):
    """Run one of our own helpers in a new process group and always reap it."""
    process = subprocess.Popen([str(part) for part in command], env=clean_environment(), start_new_session=True,
                               close_fds=True, **streams)
    try:
        yield process
    finally:
        if process.poll() is None:
            process.terminate()  # Lets the UI helper restore the clipboard first.
            try:
                process.wait(3)
            except subprocess.TimeoutExpired:
                pass
        terminate_group(process)
        for stream in (process.stdin, process.stdout, process.stderr):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass


class LineReader:
    def __init__(self, stream):
        self.fd = stream.fileno()
        self.buffer = b""

    def line(self, timeout, failure, limit=1 << 16):
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buffer:
            left = deadline - time.monotonic()
            if left <= 0:
                raise DemoError(failure)
            ready, _, _ = select.select([self.fd], [], [], left)
            if not ready:
                continue
            chunk = os.read(self.fd, 65536)
            if not chunk:
                raise DemoError(failure)
            self.buffer += chunk
            if len(self.buffer) > limit:
                raise DemoError(failure)
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line.decode(errors="replace")


def send_line(process, line):
    try:
        process.stdin.write((line + "\n").encode())
        process.stdin.flush()
    except OSError:
        raise DemoError("The Hoppscotch helper closed its input.") from None


def json_line(line, fields, failure):
    try:
        document = json.loads(line)
    except ValueError:
        raise DemoError(failure) from None
    try:
        return exact_keys(document, fields)
    except DemoError:
        raise DemoError(failure) from None


def drain(stream):
    try:
        while os.read(stream.fileno(), 65536):
            pass
    except (OSError, ValueError):
        pass


def runtime_ready(line, api_origin):
    ready = json_line(line, {"ready", "api_origin", "log_file"}, "The demo runtime reported an invalid readiness line.")
    if ready["ready"] is not True or ready["api_origin"] != api_origin:
        raise DemoError("The demo runtime is not serving the configured loopback origin.")
    log = absolute_path(ready["log_file"], "runtime log")
    info = os.lstat(log)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise DemoError("The runtime log must be a regular file owned by the operator.")
    return Path(log)


def wait_for_port(api_origin, timeout=10):
    port = int(api_origin.rsplit(":", 1)[1])
    deadline = time.monotonic() + timeout
    while True:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1):
                return
        except OSError:
            if time.monotonic() > deadline:
                raise DemoError("The demo runtime is not listening on its loopback port.") from None
            pause(0.2)


class Runtime:
    """The operator's runtime: argv [workspace], first stdout line is its readiness record."""

    def __init__(self, executable, workspace, api_origin, stderr_path):
        self.executable, self.workspace, self.api_origin = executable, workspace, api_origin
        self.stderr_path = stderr_path
        self.process = None
        self.log_file = None
        self.scratch = None

    def __enter__(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="symphony-demo-runtime-")
        env = {**clean_environment(), "HOME": self.scratch.name}
        with open(self.stderr_path, "wb") as errors:
            self.process = subprocess.Popen(
                [self.executable, self.workspace], cwd=self.scratch.name, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=errors, env=env, start_new_session=True,
                close_fds=True)
        try:
            line = LineReader(self.process.stdout).line(RUNTIME_READY_SECONDS, "The demo runtime did not become ready.")
            self.log_file = runtime_ready(line, self.api_origin)
            threading.Thread(target=drain, args=(self.process.stdout,), daemon=True).start()
            wait_for_port(self.api_origin)
        except BaseException:
            self.stop()
            raise
        return self

    def __exit__(self, *_exception):
        self.stop()

    def stop(self):
        process = self.process
        if process is None:
            return
        if process.poll() is None:
            process.send_signal(signal.SIGTERM)  # The runtime tears down its own services.
            try:
                process.wait(RUNTIME_STOP_SECONDS)
            except subprocess.TimeoutExpired:
                pass
        terminate_group(process)
        if process.stdout is not None:
            try:
                process.stdout.close()
            except OSError:
                pass
        if self.scratch is not None:
            self.scratch.cleanup()


# ---------------------------------------------------------------------------
# Native capture


class Toolbox:
    """Compile the native helpers once per run into a private temporary directory."""

    def __init__(self, recorder_source):
        self.recorder_source = recorder_source
        self.directory = None
        self.tools = None

    def get(self):
        if self.tools is None:
            self.directory = tempfile.mkdtemp(prefix="symphony-hoppscotch-")
            directory = Path(self.directory)
            ui, recorder = directory / "hoppscotch-ui", directory / "record"
            run_command("xcrun", "swiftc", HERE / "Hoppscotch.swift", "-o", ui, timeout=240)
            run_command("xcrun", "swiftc", "-target", f"{platform.machine()}-apple-macosx15.0", "-parse-as-library",
                        self.recorder_source, "-o", recorder, timeout=240)
            self.tools = {"ui": str(ui), "recorder": str(recorder)}
        return self.tools

    def close(self):
        if self.directory:
            shutil.rmtree(self.directory, ignore_errors=True)


def curl_command(scenario):
    # Only the loopback URL, fixed method, JSON content type and synthetic body are imported.
    return (f"curl -X {scenario['method']} '{scenario['url']}' -H 'Content-Type: application/json'"
            f" --data-raw '{scenario['body']}'")


def helper_spec(config, scenario):
    return {"origin": config["origin"], "request_name": config["request_name"], "url": scenario["url"],
            "method": scenario["method"], "body": scenario["body"], "curl": curl_command(scenario),
            "expected_status": scenario["expected_status"], "expected_markers": scenario["expected_markers"]}


def window_target(line):
    target = json_line(line, {"id", "width", "height", "web_top"}, "The Hoppscotch helper reported no capture target.")
    if not all(type(target[key]) is int for key in target):
        raise DemoError("The Hoppscotch helper reported no capture target.")
    if (target["id"] <= 0 or target["width"] < 900 or target["height"] < 600 or not 40 <= target["web_top"] <= 240
            or target["height"] - target["web_top"] < 450):
        raise DemoError("The Hoppscotch window must be at least 900x600 points with a visible page area.")
    return target


def validate_observation(line, scenario):
    observed = json_line(line, {"status", "markers", "url", "fresh"}, "The Hoppscotch helper reported no observation.")
    if (observed["status"] != scenario["expected_status"] or observed["markers"] != scenario["expected_markers"]
            or observed["url"] != scenario["url"] or observed["fresh"] is not True):
        raise DemoError("Hoppscotch did not show the expected response for the local request.")
    return observed


def capture_take(tools, config, scenario, hold_seconds, directory, log_file, index):
    """Prepare before recording, then record before clicking Send (as in the Bruno runner)."""
    stem = f"{index:02d}-{scenario['id']}"
    file, stop = directory / f"{stem}.mp4", directory / f"{stem}.stop"
    with open(directory / f"{stem}.helper.log", "wb") as helper_errors, \
            spawned([tools["ui"], "shot"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=helper_errors) as shot:
        send_line(shot, json.dumps(helper_spec(config, scenario)))
        reader = LineReader(shot.stdout)
        target = window_target(reader.line(PREPARE_SECONDS, "Hoppscotch could not prepare the sanitized request."))
        # Fixed framing: start below the browser tab strip and toolbar.
        crop = f"0,{target['web_top']},{target['width']},{target['height'] - target['web_top']}"
        log_start = log_file.stat().st_size
        with open(directory / f"{stem}.recorder.log", "wb") as recorder_errors, spawned(
                [tools["recorder"], target["id"], file, stop, crop, int(MAX_TAKE_SECONDS)],
                stdout=subprocess.PIPE, stderr=recorder_errors) as recorder:
            try:
                ready = LineReader(recorder.stdout).line(20, "ScreenCaptureKit could not start recording.")
                if ready != f"READY {target['id']}":
                    raise DemoError("ScreenCaptureKit could not start recording.")
                started = time.monotonic()
                pause(PRE_ROLL_SECONDS)
                send_line(shot, "recording")
                validate_observation(reader.line(ACTION_SECONDS, "Hoppscotch did not finish the request."), scenario)
                pause(hold_seconds)
                pad = MIN_TAKE_SECONDS + 0.5 - (time.monotonic() - started)
                if pad > 0:
                    pause(pad)
                if time.monotonic() - started > MAX_TAKE_SECONDS - 1:
                    raise DemoError("The take exceeded the maximum duration.")
            finally:
                stop.touch()
            try:
                finished = recorder.wait(30)
            except subprocess.TimeoutExpired:
                finished = None
            if finished != 0 or not file.is_file():
                raise DemoError("The window recording did not finalize.")
        try:
            helper_status = shot.wait(10)
        except subprocess.TimeoutExpired:
            helper_status = None
        if helper_status != 0:
            raise DemoError("The Hoppscotch helper did not finish cleanly.")
    with open(log_file, "rb") as log:
        log.seek(log_start)
        excerpt = log.read(1 << 20)
    if not excerpt:
        raise DemoError("The runtime log did not record the request sent from Hoppscotch.")
    (directory / f"{stem}.runtime.log").write_bytes(excerpt)
    return file


def probe(file):
    try:
        media = json.loads(run_command("ffprobe", "-v", "error", "-show_format", "-show_streams", "-of", "json", file))
        streams = media["streams"]
        duration = float(media["format"]["duration"])
        width, height = int(streams[0]["width"]), int(streams[0]["height"])
        codec, kind = streams[0].get("codec_name"), streams[0].get("codec_type")
    except (KeyError, IndexError, TypeError, ValueError) as error:
        if isinstance(error, DemoError):
            raise
        raise DemoError("ffprobe could not read the recording.") from None
    if len(streams) != 1 or kind != "video" or codec != "h264" or duration <= 0:
        raise DemoError("The recording must contain exactly one silent H.264 video track.")
    return {"duration": duration, "width": width, "height": height}


def ocr(ui, image):
    try:
        lines = json.loads(run_command(ui, "ocr", image, timeout=60))
    except ValueError as error:
        if isinstance(error, DemoError):
            raise
        raise DemoError("OCR returned an invalid result.") from None
    fields = {"text", "x", "y", "width", "height"}
    if not isinstance(lines, list) or not all(
            isinstance(line, dict) and set(line) == fields and isinstance(line["text"], str)
            and all(isinstance(line[key], (int, float)) for key in fields - {"text"}) for line in lines):
        raise DemoError("OCR returned an invalid result.")
    return lines


def compact(value):
    return re.sub(r"\s+", "", value).lower()


def same_row(first, second):
    a = first["y"] + first["height"] / 2
    b = second["y"] + second["height"] / 2
    return abs(a - b) <= max(first["height"], second["height"])


def ocr_proves(lines, scenario):
    """Prove from the final frame: local URL above, status row, markers below it in the response pane."""
    needle = compact(scenario["url"].split("://", 1)[1])
    status = str(scenario["expected_status"])
    urls = [line for line in lines if needle in compact(line["text"])]
    labels = [line for line in lines if compact(line["text"]).startswith("status")]
    rows = []
    for label in labels:
        for value in lines:
            if status in re.findall(r"[0-9]+", value["text"]) and (
                    value is label or (same_row(label, value) and value["x"] >= label["x"])):
                rows.append(label)
                break
    if not urls or not rows:
        raise DemoError("The final frame does not show the local URL and expected status.")
    for row in rows:
        above = any(url["y"] + url["height"] <= row["y"] + row["height"] / 2 for url in urls)
        body = [line for line in lines if line["y"] >= row["y"] + row["height"] / 2 and line["x"] >= row["x"] - 0.05]
        if above and all(any(marker.lower() in line["text"].lower() for line in body)
                         for marker in scenario["expected_markers"]):
            return True
    raise DemoError("The final frame does not show the expected response markers below the status.")


def verify_take(ui, file, scenario):
    media = probe(file)
    if not MIN_TAKE_SECONDS <= media["duration"] <= MAX_TAKE_SECONDS + 1 or media["width"] < 900:
        raise DemoError("A take is outside the 10-45 second window or too small.")
    final = file.with_suffix(".final.png")
    run_command("ffmpeg", "-v", "error", "-nostdin", "-ss", f"{max(media['duration'] - 1.0, 0):.3f}", "-i", file,
                "-frames:v", "1", final, timeout=60)
    ocr_proves(ocr(ui, final), scenario)
    run_command("ffmpeg", "-v", "error", "-nostdin", "-i", file, "-vf", "fps=1/2,scale=480:-2,tile=4x6",
                "-frames:v", "1", file.with_suffix(".contact.png"), timeout=120)
    return {**media, "file": file}


def file_digest(file):
    digest, size = hashlib.sha256(), 0
    with open(file, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


def fsync_path(path, directory=False):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def atomic_write(path, data):
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise
    fsync_path(path.parent)


def concatenate(takes, destination, directory):
    if len({(take["width"], take["height"]) for take in takes}) != 1:
        raise DemoError("The takes have different dimensions and cannot be joined losslessly.")
    listing = directory / "clips.txt"
    listing.write_text("".join("file '{}'\n".format(str(take["file"]).replace("'", "'\\''")) for take in takes))
    partial = destination.with_name("demo.partial.mp4")
    if partial.exists():
        partial.unlink()
    # Stream copy keeps normal speed and the planned causal order.
    run_command("ffmpeg", "-v", "error", "-nostdin", "-f", "concat", "-safe", "0", "-i", listing, "-map", "0:v:0",
                "-c", "copy", "-an", "-movflags", "+faststart", partial, timeout=240)
    os.chmod(partial, 0o600)
    media = probe(partial)
    expected = sum(take["duration"] for take in takes)
    if abs(media["duration"] - expected) > 0.5 * len(takes) + 0.5:
        raise DemoError("The joined video does not match the recorded takes.")
    fsync_path(partial)
    os.replace(partial, destination)
    fsync_path(destination.parent)
    return media["duration"]


# ---------------------------------------------------------------------------
# Artifact and manifest


def artifact_head(workspace, run, repository):
    head = run_command(*GIT, "rev-parse", "--verify", "HEAD^{commit}", cwd=workspace).decode().strip()
    tracked = run_command(*GIT, "status", "--porcelain", "--untracked-files=no", cwd=workspace)
    if head != run["artifact"]["heads"][repository]["head"] or tracked.strip():
        raise DemoError("The workspace HEAD does not match the reviewed artifact.")
    return head


def digest_json(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def binding(config, run, repository, head):
    settings = {key: config[key] for key in sorted(config) if key != "evidence_directory"}
    return {"issue_id": run["issue_id"], "revision": run["artifact"]["revision"], "repository": repository,
            "head": head, "config_sha256": digest_json(settings)}


class Ledger:
    """Private manifest binding issue, artifact and video bytes; rewritten with fsync/replace."""

    def __init__(self, root, bound):
        self.bound = bound
        self.directory = Path(root) / digest_json(bound)[:32]
        self.path = self.directory / "manifest.json"

    @contextmanager
    def locked(self):
        self.directory.mkdir(mode=0o700, exist_ok=True)
        private_directory(str(self.directory), "demo evidence directory")
        descriptor = os.open(self.directory / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise DemoError("Another demo run holds this artifact.") from None
            yield self
        finally:
            os.close(descriptor)

    def read(self):
        if not self.path.exists():
            return None
        private_file(str(self.path), "demo manifest")
        try:
            state = json.loads(self.path.read_text())
        except ValueError:
            raise DemoError("The private demo manifest is corrupt.") from None
        if not isinstance(state, dict) or state.get("version") != 1 or state.get("binding") != self.bound:
            raise DemoError("The private demo manifest belongs to another artifact.")
        return state

    def write(self, state):
        atomic_write(self.path, (json.dumps(state, sort_keys=True, indent=2) + "\n").encode())

    def video(self, state):
        file = self.directory / VIDEO_NAME
        private_file(str(file), "demo video")
        sha, size = file_digest(file)
        if sha != state["video"]["sha256"] or size != state["video"]["size"]:
            raise DemoError("The recorded video changed after verification.")
        probe(file)
        return file, sha, size


def recorded_state(ledger, plan, attempt, duration):
    sha, size = file_digest(ledger.directory / VIDEO_NAME)
    logs = []
    for file in sorted((ledger.directory / attempt).glob("*.runtime.log")):
        log_sha, log_size = file_digest(file)
        logs.append({"file": str(file.relative_to(ledger.directory)), "sha256": log_sha, "size": log_size})
    if len(logs) != len(plan["scenarios"]):
        raise DemoError("Each recorded scenario needs its original application log.")
    state = {"version": 1, "binding": ledger.bound, "plan": plan, "attempt": attempt,
             "video": {"sha256": sha, "size": size, "duration": duration},
             "application_logs": logs,
             "created_link": None, "request_links": None, "asset": None, "attachment": None}
    ledger.write(state)
    return state


def application_logs(ledger, state):
    entries = state.get("application_logs")
    if not isinstance(entries, list) or not 1 <= len(entries) <= MAX_SCENARIOS:
        raise DemoError("The original application logs are missing.")
    content = []
    for entry in entries:
        relative = Path(entry["file"])
        if relative.is_absolute() or ".." in relative.parts:
            raise DemoError("The application log path is invalid.")
        file = ledger.directory / relative
        private_file(str(file), "application log")
        if file_digest(file) != (entry["sha256"], entry["size"]) or entry["size"] > 16_384:
            raise DemoError("The original application log changed.")
        content.append(file.read_text())
    result = "\n".join(content)
    if len(result.encode()) > 16_384:
        raise DemoError("The application logs exceed the review bound.")
    return result


def record_demo(config, request, confirm_artifact, ledger, toolbox):
    attempt = ledger.directory / f"attempt-{time.time_ns()}"
    attempt.mkdir(mode=0o700)
    plan = request["demo_plan"]
    (attempt / "demo-plan.json").write_text(json.dumps(plan, indent=2) + "\n")
    tools = toolbox.get()
    takes = []
    with Runtime(config["runtime"], request["workspace"], config["api_origin"], attempt / "runtime-stderr.log") as runtime:
        for index, identifier in enumerate(plan["scenarios"], 1):
            scenario = config["scenarios"][identifier]
            file = capture_take(tools, config, scenario, plan["hold_seconds"], attempt, runtime.log_file, index)
            takes.append(verify_take(tools["ui"], file, scenario))
    duration = concatenate(takes, ledger.directory / VIDEO_NAME, attempt)
    confirm_artifact()
    return recorded_state(ledger, plan, attempt.name, duration)


# ---------------------------------------------------------------------------
# Request links


def verify_links_in_ui(tools, config, links):
    output = run_command(tools["ui"], "links", input=json.dumps({"origin": config["origin"], "links": links}).encode(),
                         timeout=90, explain=True)
    result = json_line(output.decode(errors="replace").strip(), {"verified"}, "Hoppscotch did not verify the links.")
    if result["verified"] != links:
        raise DemoError("Hoppscotch did not show every configured request link.")
    return [share_link(link, config["origin"]) for link in links]


def create_share(tools, config, scenario):
    output = run_command(tools["ui"], "share", input=json.dumps(helper_spec(config, scenario)).encode(),
                         timeout=120, explain=True)
    result = json_line(output.decode(errors="replace").strip(), {"link"}, "Hoppscotch did not return a share link.")
    return share_link(result["link"], config["origin"])


def resolve_links(config, ledger, state, toolbox):
    if config["request_links"]:
        links = verify_links_in_ui(toolbox.get(), config, config["request_links"])
    elif state.get("created_link"):
        links = verify_links_in_ui(toolbox.get(), config, [state["created_link"]])
    elif config["allow_sanitized_share"]:
        last = config["scenarios"][state["plan"]["scenarios"][-1]]
        link = create_share(toolbox.get(), config, last)
        state = {**state, "created_link": link}
        ledger.write(state)
        links = [link]
    else:
        links = []
    state = {**state, "request_links": links}
    ledger.write(state)
    return state


# ---------------------------------------------------------------------------
# Linear


def load_linear_client(path):
    owned_file(path, "Linear client module", suffix=".py")
    spec = importlib.util.spec_from_file_location("symphony_operator_linear_client", path)
    if spec is None or spec.loader is None:
        raise DemoError("The Linear client module cannot be loaded.")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    if not callable(getattr(module, "fetch_key", None)) or not callable(getattr(module, "graphql", None)):
        raise DemoError("The Linear client module must define fetch_key() and graphql(key, query, variables).")
    return module


def fetch_key(client):
    key = client.fetch_key()
    if not isinstance(key, str) or not key.strip():
        raise DemoError("The Linear client returned no key.")
    return key


def attachment_intent(issue_id, revision, sha, asset):
    return {"id": str(uuid5(ATTACHMENT_NAMESPACE, f"{issue_id}\0{revision}\0{sha}")), "url": asset,
            "title": f"Hoppscotch demo {sha[:12]}"}


def publish(config, run, ledger, state, file, sha, size):
    client = load_linear_client(config["linear_client"])
    key = fetch_key(client)
    issue, revision = run["issue_id"], run["artifact"]["revision"]
    try:
        if state["asset"] is None:
            # upload() re-reads the persisted bytes, checks the hash and reads the asset back.
            asset = linear_video.upload(file, key, expected_sha256=sha)
            linear_video.inline_video_markdown(asset)
            state = {**state, "asset": asset}
            ledger.write(state)
        else:
            linear_video.verify_asset(state["asset"], key, sha, size)
        intent = attachment_intent(issue, revision, sha, state["asset"])
        if state["attachment"] not in (None, intent):
            raise DemoError("The persisted attachment differs from the current video binding.")
        linear_video.ensure_attachment(client.graphql, key, issue, intent)
    except DemoError:
        raise
    except (ValueError, KeyError, TypeError, OSError):
        raise DemoError("Linear did not confirm the private video upload and attachment.") from None
    if state["attachment"] is None:
        state = {**state, "attachment": intent}
        ledger.write(state)
    return state


def receipt(state, revision):
    return {"revision": revision, "video_url": state["asset"], "video_sha256": state["video"]["sha256"],
            "client": CLIENT, "request_links": state["request_links"]}


# ---------------------------------------------------------------------------
# Modes


def capture(config, repository, request, toolbox):
    run, workspace = request["run"], request["workspace"]
    head = artifact_head(workspace, run, repository)

    def confirm_artifact():
        if artifact_head(workspace, run, repository) != head:
            raise DemoError("The workspace changed during the demo.")

    ledger = Ledger(config["evidence_directory"], binding(config, run, repository, head))
    with ledger.locked():
        state = ledger.read()
        if state is None:
            state = record_demo(config, request, confirm_artifact, ledger, toolbox)
        file, sha, size = ledger.video(state)
        if state["request_links"] is None:
            state = resolve_links(config, ledger, state, toolbox)
        confirm_artifact()
        state = publish(config, run, ledger, state, file, sha, size)
        confirm_artifact()
        return receipt(state, run["artifact"]["revision"])


def verify(config, repository, request):
    run = request["run"]
    head = artifact_head(request["workspace"], run, repository)
    ledger = Ledger(config["evidence_directory"], binding(config, run, repository, head))
    with ledger.locked():
        state = ledger.read()
        if state is None or None in (state.get("asset"), state.get("attachment"), state.get("request_links")):
            raise DemoError("No confirmed demo exists for this artifact.")
        if request["receipt"] != receipt(state, run["artifact"]["revision"]):
            raise DemoError("The demo receipt is stale or differs from the private manifest.")
        file, sha, size = ledger.video(state)
        intent = attachment_intent(run["issue_id"], run["artifact"]["revision"], sha, state["asset"])
        if state["attachment"] != intent:
            raise DemoError("The private manifest attachment differs from the video binding.")
        client = load_linear_client(config["linear_client"])
        key = fetch_key(client)
        try:
            linear_video.verify_asset(state["asset"], key, sha, size)
            nodes = client.graphql(key, ATTACHMENT_QUERY, {"id": intent["id"]})["attachments"]["nodes"]
        except (ValueError, KeyError, TypeError, OSError):
            raise DemoError("Linear did not confirm the private video asset.") from None
        if nodes != [{**intent, "issue": {"id": run["issue_id"]}}]:
            raise DemoError("Linear does not show the exact demo attachment on this issue.")
        logs = application_logs(ledger, state)
    return {"verified": True, "application_logs": logs}


def main(argv, stdin, stdout):
    if len(argv) == 2:
        mode = "capture"
    elif len(argv) == 3 and argv[2] == "verify":
        mode = "verify"
    else:
        raise DemoError("Usage: native_api_demo.py /absolute/private/profile.json [verify]")
    profile = load_profile(argv[1])
    config = validate_config(profile.get("demo_config"))
    repository = text(profile.get("repository"), 200, "repository")
    raw = stdin.read(MAX_INPUT + 1)
    if len(raw) > MAX_INPUT:
        raise DemoError("The input is too large.")
    try:
        payload = json.loads(raw)
    except ValueError:
        raise DemoError("The input is not valid JSON.") from None
    request = validate_input(payload, config, repository, mode)
    if mode == "capture":
        toolbox = Toolbox(config["recorder_source"])
        try:
            result = capture(config, repository, request, toolbox)
        finally:
            toolbox.close()
    else:
        result = verify(config, repository, request)
    stdout.write(json.dumps(result, separators=(",", ":")) + "\n")
    stdout.flush()


def entry(argv, stdin, stdout, stderr):
    try:
        main(argv, stdin, stdout)
        return 0
    except DemoError as error:
        stderr.write(f"Native API demo failed: {error}\n")
    except Exception:  # Never surface third-party payloads, credentials or tracebacks.
        stderr.write("Native API demo failed: an unexpected error occurred.\n")
    return 1


def terminate(_signal, _frame):
    raise SystemExit(143)  # Runs every finally block: runtime, helper and recorder cleanup.


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGTERM, terminate)
    sys.exit(entry(sys.argv, sys.stdin, sys.stdout, sys.stderr))
