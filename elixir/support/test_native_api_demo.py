#!/usr/bin/env python3
"""Native API demo regressions with fake runtime, Linear client and commands only.

No UI, recorder, network, Linear or application service is reached: every external
boundary (git, ffprobe, the Hoppscotch helper, linear_video) is patched.
"""

import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import native_api_demo as demo  # noqa: E402

SECRET = "lin_api_secret_do_not_print"
REVISION, HEAD, BASE = "a" * 40, "b" * 40, "c" * 40
ISSUE = "6f1c2f3e-8d4b-4a5e-9c1d-2b3a4c5d6e7f"
ORIGIN = "https://hoppscotch.internal.example.test"
ASSET = "https://uploads.linear.app/workspace/video/demo.mp4"
LINK = ORIGIN + "/r/AbCd1234"


class Fixture(unittest.TestCase):
    def setUp(self):
        self.root = Path(os.path.realpath(tempfile.mkdtemp()))
        self.addCleanup(shutil.rmtree, self.root, True)
        os.chmod(self.root, 0o700)
        private = self.root / "private"
        private.mkdir(mode=0o700)
        (private / "evidence").mkdir(mode=0o700)
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        for name, mode in (("runtime", 0o700), ("linear_client.py", 0o600), ("Record.swift", 0o600)):
            (private / name).write_text("# fake\n")
            os.chmod(private / name, mode)
        self.raw_config = {
            "origin": ORIGIN, "request_name": "Provider webhook", "api_origin": "http://127.0.0.1:4010",
            "scenarios": {"accepted": {
                "method": "POST", "path": "/api/v1/providers/example/hook",
                "body": {"event": "order.created", "id": "evt_synthetic_1"},
                "expected_status": 200, "expected_markers": ["queued"]}},
            "runtime": str(private / "runtime"), "evidence_directory": str(private / "evidence"),
            "linear_client": str(private / "linear_client.py"), "recorder_source": str(private / "Record.swift"),
        }
        self.config = demo.validate_config(self.raw_config)
        self.run_record = {"run_id": "run-1", "issue_id": ISSUE,
                           "artifact": {"revision": REVISION, "heads": {"repo": {"base": BASE, "head": HEAD}}}}

    def config_with(self, **changes):
        return {**self.raw_config, **changes}

    def ledger_with_video(self, **state_changes):
        ledger = demo.Ledger(self.config["evidence_directory"], demo.binding(self.config, self.run_record, "repo", HEAD))
        ledger.directory.mkdir(mode=0o700)
        video = ledger.directory / demo.VIDEO_NAME
        video.write_bytes(b"synthetic mp4 bytes")
        os.chmod(video, 0o600)
        sha, size = demo.file_digest(video)
        state = {"version": 1, "binding": ledger.bound, "plan": {"scenarios": ["accepted"], "hold_seconds": 5},
                 "attempt": "attempt-1", "video": {"sha256": sha, "size": size, "duration": 12.0},
                 "created_link": None, "request_links": [], "asset": None, "attachment": None, **state_changes}
        attempt = ledger.directory / "attempt-1"
        attempt.mkdir(mode=0o700)
        log = attempt / "01-accepted.runtime.log"
        log.write_text('{"message":"webhook.processing","data":"masked"}\n')
        log.chmod(0o600)
        log_sha, log_size = demo.file_digest(log)
        state["application_logs"] = [{"file": "attempt-1/01-accepted.runtime.log", "sha256": log_sha, "size": log_size}]
        ledger.write(state)
        return ledger, state, video, sha, size


class ValidationTest(Fixture):
    def test_rejects_non_loopback_and_public_targets(self):
        for api_origin in ("http://localhost:4010", "http://10.0.0.5:4010", "https://127.0.0.1:4010",
                           "http://127.0.0.1:4010/x", "http://127.0.0.1:80"):
            with self.assertRaises(demo.DemoError, msg=api_origin):
                demo.validate_config(self.config_with(api_origin=api_origin))
        for origin in ("https://hoppscotch.io", "https://app.hoppscotch.io", "http://hoppscotch.internal.example.test",
                       ORIGIN + "/path"):
            with self.assertRaises(demo.DemoError, msg=origin):
                demo.validate_config(self.config_with(origin=origin))

    def test_rejects_unknown_fields_credentials_and_foreign_links(self):
        with self.assertRaises(demo.DemoError):
            demo.validate_config(self.config_with(extra=True))
        scenario = dict(self.raw_config["scenarios"]["accepted"], body={"event": "x", "api_key": "k"})
        with self.assertRaises(demo.DemoError):
            demo.validate_config(self.config_with(scenarios={"accepted": scenario}))
        scenario = dict(self.raw_config["scenarios"]["accepted"], expected_markers=["order.created"])
        with self.assertRaises(demo.DemoError):  # A marker echoed from the request proves nothing.
            demo.validate_config(self.config_with(scenarios={"accepted": scenario}))
        for link in ("https://hoppscotch.io/r/AbCd1234", ORIGIN + "/r/AbCd1234?x=1", ORIGIN + "/settings"):
            with self.assertRaises(demo.DemoError, msg=link):
                demo.validate_config(self.config_with(request_links=[link]))

    def test_rejects_invalid_model_plan(self):
        scenarios = self.config["scenarios"]
        for plan in ({"scenarios": [], "hold_seconds": 5}, {"scenarios": ["other"], "hold_seconds": 5},
                     {"scenarios": ["accepted", "accepted"], "hold_seconds": 5},
                     {"scenarios": ["accepted"], "hold_seconds": 9}, {"scenarios": ["accepted"], "hold_seconds": True},
                     {"scenarios": ["accepted"], "hold_seconds": 5, "command": "rm -rf /"}):
            with self.assertRaises(demo.DemoError, msg=plan):
                demo.validate_plan(plan, scenarios)
        self.assertEqual(demo.validate_plan({"scenarios": ["accepted"], "hold_seconds": 4}, scenarios)["hold_seconds"], 4)

    def test_rejects_mismatched_artifact_and_receipt(self):
        with self.assertRaises(demo.DemoError):
            demo.validate_run(self.run_record, "other-repo")
        receipt = {"revision": "d" * 40, "video_url": ASSET, "video_sha256": "e" * 64, "client": "hoppscotch",
                   "request_links": []}
        payload = {"run": self.run_record, "workspace": str(self.workspace), "receipt": receipt}
        with self.assertRaises(demo.DemoError):
            demo.validate_input(payload, self.config, "repo", "verify")
        with patch.object(demo, "run_command", side_effect=[f"{'f' * 40}\n".encode(), b""]):
            with self.assertRaises(demo.DemoError):
                demo.artifact_head(str(self.workspace), self.run_record, "repo")
        with patch.object(demo, "run_command", side_effect=[f"{HEAD}\n".encode(), b" M lib/app.ex\n"]):
            with self.assertRaises(demo.DemoError):
                demo.artifact_head(str(self.workspace), self.run_record, "repo")

    def test_helper_contract_carries_only_synthetic_local_request(self):
        scenario = self.config["scenarios"]["accepted"]
        spec = demo.helper_spec(self.config, scenario)
        # Must match the exact key set Hoppscotch.swift Spec accepts.
        self.assertEqual(set(spec), {"origin", "request_name", "url", "method", "body", "curl", "expected_status",
                                     "expected_markers"})
        self.assertTrue(spec["curl"].startswith(f"curl -X POST '{scenario['url']}' "))
        self.assertNotIn("uthorization", spec["curl"])
        self.assertEqual(scenario["url"], "http://127.0.0.1:4010/api/v1/providers/example/hook")

    def test_runtime_and_observation_fail_closed(self):
        with self.assertRaises(demo.DemoError):
            demo.runtime_ready(json.dumps({"ready": True, "api_origin": "http://127.0.0.1:9999", "log_file": "/tmp/x"}),
                               self.config["api_origin"])
        scenario = self.config["scenarios"]["accepted"]
        good = {"status": 200, "markers": ["queued"], "url": scenario["url"], "fresh": True}
        demo.validate_observation(json.dumps(good), scenario)
        for change in ({"fresh": False}, {"status": 500}, {"url": "http://127.0.0.1:4010/other"}, {"markers": []}):
            with self.assertRaises(demo.DemoError, msg=change):
                demo.validate_observation(json.dumps({**good, **change}), scenario)
        with self.assertRaises(demo.DemoError):
            demo.window_target(json.dumps({"id": 7, "width": 1400, "height": 900}))

    def test_ocr_requires_url_status_and_marker_in_context(self):
        scenario = self.config["scenarios"]["accepted"]
        url = {"text": "127.0.0.1:4010/api/v1/providers/example/hook", "x": 0.3, "y": 0.10, "width": 0.4, "height": 0.02}
        status = {"text": "Status: 200 • OK", "x": 0.5, "y": 0.50, "width": 0.1, "height": 0.02}
        marker = {"text": '"result": "queued"', "x": 0.52, "y": 0.60, "width": 0.2, "height": 0.02}
        self.assertTrue(demo.ocr_proves([url, status, marker], scenario))
        with self.assertRaises(demo.DemoError):  # Marker above the status row is not in the response pane.
            demo.ocr_proves([url, status, {**marker, "y": 0.2}], scenario)
        with self.assertRaises(demo.DemoError):
            demo.ocr_proves([url, {**status, "text": "Status: 500"}, marker], scenario)


class LedgerAndLinearTest(Fixture):
    def setUp(self):
        super().setUp()
        self.client = SimpleNamespace(fetch_key=lambda: SECRET, graphql=lambda *args: None)
        patcher = patch.object(demo, "load_linear_client", return_value=self.client)
        patcher.start()
        self.addCleanup(patcher.stop)
        probe = patch.object(demo, "probe", return_value={"duration": 12.0, "width": 1400, "height": 800})
        probe.start()
        self.addCleanup(probe.stop)

    def test_sha_drift_is_rejected(self):
        ledger, state, video, _sha, _size = self.ledger_with_video()
        video.write_bytes(b"tampered bytes!!!!!")
        with self.assertRaises(demo.DemoError):
            ledger.video(state)

    def test_unconfirmed_upload_fails_and_persists_nothing(self):
        ledger, state, video, sha, size = self.ledger_with_video()
        with patch.object(demo.linear_video, "upload", side_effect=ValueError("readback mismatch")), \
                patch.object(demo.linear_video, "ensure_attachment") as attach:
            with self.assertRaises(demo.DemoError):
                demo.publish(self.config, self.run_record, ledger, state, video, sha, size)
        attach.assert_not_called()
        self.assertIsNone(ledger.read()["asset"])

    def test_retry_reuses_uploaded_asset_and_deterministic_attachment(self):
        ledger, state, video, sha, size = self.ledger_with_video()
        with patch.object(demo.linear_video, "upload", return_value=ASSET) as upload, \
                patch.object(demo.linear_video, "verify_asset") as verify_asset, \
                patch.object(demo.linear_video, "ensure_attachment") as attach:
            first = demo.publish(self.config, self.run_record, ledger, state, video, sha, size)
            second = demo.publish(self.config, self.run_record, ledger, ledger.read(), video, sha, size)
        upload.assert_called_once_with(video, SECRET, expected_sha256=sha)
        verify_asset.assert_called_once_with(ASSET, SECRET, sha, size)
        self.assertEqual(first, second)
        intents = [call.args[3] for call in attach.call_args_list]
        self.assertEqual(intents[0], intents[1])
        self.assertEqual(intents[0], demo.attachment_intent(ISSUE, REVISION, sha, ASSET))
        self.assertNotIn(SECRET, ledger.path.read_text())

    def test_capture_reuses_confirmed_manifest_without_recording(self):
        ledger, _state, _video, sha, size = self.ledger_with_video(request_links=[LINK], asset=ASSET)
        request = {"run": self.run_record, "workspace": str(self.workspace),
                   "demo_plan": {"scenarios": ["accepted"], "hold_seconds": 5}}
        toolbox = SimpleNamespace(get=lambda: self.fail("no native helper may be built on reuse"))
        with patch.object(demo, "artifact_head", return_value=HEAD), \
                patch.object(demo, "record_demo", side_effect=AssertionError("re-recorded")), \
                patch.object(demo.linear_video, "upload", side_effect=AssertionError("re-uploaded")), \
                patch.object(demo.linear_video, "verify_asset"), patch.object(demo.linear_video, "ensure_attachment"):
            result = demo.capture(self.config, "repo", request, toolbox)
        self.assertEqual(result, {"revision": REVISION, "video_url": ASSET, "video_sha256": sha,
                                  "client": "hoppscotch", "request_links": [LINK]})

    def verify_request(self, receipt):
        return {"run": self.run_record, "workspace": str(self.workspace), "receipt": receipt}

    def confirmed(self):
        ledger, state, _video, sha, _size = self.ledger_with_video(request_links=[], asset=ASSET)
        intent = demo.attachment_intent(ISSUE, REVISION, sha, ASSET)
        ledger.write({**state, "attachment": intent})
        return demo.receipt(ledger.read(), REVISION), intent

    def test_verify_reads_back_exact_attachment(self):
        receipt, intent = self.confirmed()
        self.client.graphql = lambda key, query, variables: {
            "attachments": {"nodes": [{**intent, "issue": {"id": ISSUE}}]}}
        with patch.object(demo, "artifact_head", return_value=HEAD), patch.object(demo.linear_video, "verify_asset"):
            result = demo.verify(self.config, "repo", self.verify_request(receipt))
            self.assertTrue(result["verified"])
            self.assertIn('"data":"masked"', result["application_logs"])
        self.client.graphql = lambda key, query, variables: {
            "attachments": {"nodes": [{**intent, "issue": {"id": "00000000-0000-4000-8000-000000000000"}}]}}
        with patch.object(demo, "artifact_head", return_value=HEAD), patch.object(demo.linear_video, "verify_asset"):
            with self.assertRaises(demo.DemoError):
                demo.verify(self.config, "repo", self.verify_request(receipt))

    def test_verify_rejects_stale_receipt(self):
        receipt, _intent = self.confirmed()
        with patch.object(demo, "artifact_head", return_value=HEAD):
            with self.assertRaises(demo.DemoError):
                demo.verify(self.config, "repo", self.verify_request({**receipt, "video_sha256": "0" * 64}))
            with self.assertRaises(demo.DemoError):
                demo.verify(self.config, "repo", self.verify_request({**receipt, "request_links": [LINK]}))

    def test_entry_never_prints_secrets(self):
        receipt, _intent = self.confirmed()
        profile = self.root / "private" / "profile.json"
        profile.write_text(json.dumps({"repository": "repo", "demo_config": self.raw_config}))
        os.chmod(profile, 0o600)
        stdin = io.StringIO(json.dumps(self.verify_request(receipt)))
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.object(demo, "artifact_head", return_value=HEAD), \
                patch.object(demo.linear_video, "verify_asset", side_effect=ValueError(f"denied for {SECRET}")):
            code = demo.entry(["native_api_demo.py", str(profile), "verify"], stdin, stdout, stderr)
        self.assertEqual(code, 1)
        self.assertEqual(stdout.getvalue(), "")
        self.assertNotIn(SECRET, stderr.getvalue())
        with patch.object(demo, "artifact_head", return_value=HEAD), \
                patch.object(demo.linear_video, "verify_asset", side_effect=RuntimeError(SECRET)):
            demo.entry(["native_api_demo.py", str(profile), "verify"], io.StringIO(json.dumps(self.verify_request(receipt))),
                       stdout, stderr)
        self.assertNotIn(SECRET, stderr.getvalue() + stdout.getvalue())


if __name__ == "__main__":
    unittest.main()
