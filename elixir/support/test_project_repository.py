"""Exercise real Git boundaries without contacting providers or a tracker."""

import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import project_repository as repo


class RepositoryTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.workspace = self.root / "candidate"
        self.workspace.mkdir()
        repo.git(self.workspace, "init", "--template=")
        (self.workspace / "source.txt").write_text("before\n")
        (self.workspace / "other.txt").write_text("unchanged\n")
        (self.workspace / ".gitignore").write_text("ignored/\n")
        repo.git(self.workspace, "add", ".")
        repo.git(self.workspace, "-c", "user.name=Example", "-c", "user.email=example@example.test",
                 "commit", "--no-gpg-sign", "-m", "Baseline")
        self.base = repo.git(self.workspace, "rev-parse", "HEAD").decode().strip()
        self.profile = {"base": self.base, "repository": "example/service", "allowed_paths": ["source.txt"],
                        "audit_directory": str(self.root / "audit"), "author_name": "Example",
                        "author_email": "example@example.test", "commit_subject": "Fix scoped behavior"}
        (self.root / "audit").mkdir()
        (self.workspace / "source.txt").write_text("after\n")
        self.diff = repo.git(self.workspace, "diff", "--no-ext-diff").decode()
        repo.git(self.workspace, "checkout", "--", "source.txt")

    def apply(self, diff=None):
        diff = (diff or self.diff).encode()
        command = [sys.executable, "-I", "-S", "-c", repo.APPLY, base64.b64encode(diff).decode(),
                   repo.digest(diff), json.dumps(self.profile["allowed_paths"])]
        return subprocess.run(command, cwd=self.workspace, capture_output=True, text=True)

    def staged(self):
        path = self.root / "audit/candidate.patch"
        path.write_text(self.diff)
        return {"staged": {"base_head": self.base, "patch_sha256": repo.digest(self.diff.encode())}}

    def test_only_the_drained_exact_patch_is_committed_and_observed(self):
        self.assertEqual(repo.observe(self.workspace, self.profile), {"artifact": None})
        self.assertEqual(self.apply().returncode, 0)
        with self.assertRaises(ValueError):
            repo.observe(self.workspace, self.profile)
        result = repo.accept(self.workspace, self.profile, self.staged())
        artifact = result["artifact"]
        self.assertNotEqual(artifact["revision"], self.base)
        self.assertEqual(artifact["heads"]["example/service"]["base"], self.base)
        self.assertEqual(artifact["revision"], artifact["heads"]["example/service"]["head"])
        self.assertEqual(repo.observe(self.workspace, self.profile), result)

    def test_ignored_writes_cannot_hide_from_acceptance(self):
        self.assertEqual(self.apply().returncode, 0)
        (self.workspace / "ignored").mkdir()
        (self.workspace / "ignored/payload").write_text("unexpected executable data")
        with self.assertRaisesRegex(ValueError, "ignored files"):
            repo.accept(self.workspace, self.profile, self.staged())

    def test_patch_verifier_does_not_import_repository_python_modules(self):
        (self.workspace / "hashlib.py").write_text("raise RuntimeError('repository import executed')")
        self.assertEqual(self.apply().returncode, 0)

    def test_rejects_a_patch_outside_the_enrolled_paths_before_writing(self):
        attack = self.diff.replace("source.txt", "other.txt")
        self.assertNotEqual(self.apply(attack).returncode, 0)
        self.assertEqual((self.workspace / "other.txt").read_text(), "unchanged\n")
        self.assertEqual(repo.git(self.workspace, "status", "--porcelain"), b"")

    def test_allows_a_new_text_test_but_rejects_executable_or_symlink_modes(self):
        self.profile["allowed_paths"].append("regression.txt")
        diff = "diff --git a/regression.txt b/regression.txt\nnew file mode 100644\n--- /dev/null\n+++ b/regression.txt\n@@ -0,0 +1 @@\n+regression\n"
        for mode in ("100755", "120000", "160000"):
            self.assertNotEqual(self.apply(diff.replace("100644", mode)).returncode, 0)
            self.assertFalse((self.workspace / "regression.txt").exists())
        self.assertEqual(self.apply(diff).returncode, 0)

    def test_ambiguous_scope_consultation_is_reused_after_restart_and_failures_do_not_repeat(self):
        request = {"classifier": {"provider": "codex"}, "run": {"requirements_revision": "a" * 64},
                   "packet": {"description": "Ambiguous synthetic scope"}}
        with patch.object(repo, "call_provider", return_value={"scope": "implementation", "summary": "Bounded change"}) as call:
            first = repo.classify(self.profile, request)
            self.assertEqual(repo.classify(self.profile, request), first)
            self.assertEqual(call.call_count, 1)
        request["run"]["requirements_revision"] = "b" * 64
        with patch.object(repo, "call_provider", side_effect=ValueError("provider interrupted")) as call:
            with self.assertRaises(ValueError):
                repo.classify(self.profile, request)
            with self.assertRaises(FileExistsError):
                repo.classify(self.profile, request)
            self.assertEqual(call.call_count, 1)

    def test_rejects_modified_bytes_even_when_the_changed_path_is_authorized(self):
        self.assertEqual(self.apply().returncode, 0)
        (self.workspace / "source.txt").write_text("after\nextra\n")
        with self.assertRaisesRegex(ValueError, "differs from proposal"):
            repo.accept(self.workspace, self.profile, self.staged())
        self.assertEqual(repo.git(self.workspace, "rev-parse", "HEAD").decode().strip(), self.base)

    def test_rejects_an_extra_change_and_a_replaced_proposal(self):
        self.assertEqual(self.apply().returncode, 0)
        request = self.staged()
        (self.workspace / "other.txt").write_text("unexpected\n")
        with self.assertRaises(ValueError):
            repo.accept(self.workspace, self.profile, request)
        repo.git(self.workspace, "checkout", "--", "other.txt")
        (self.root / "audit/candidate.patch").write_text("replaced")
        with self.assertRaisesRegex(ValueError, "proposal changed"):
            repo.accept(self.workspace, self.profile, request)

    def test_snapshot_excludes_secrets_and_symlink_escape(self):
        (self.workspace / ".env").write_text("private")
        with self.assertRaises(ValueError):
            repo.snapshot(self.workspace, [".env"])
        outside = self.root / "outside.txt"
        outside.write_text("unrelated")
        (self.workspace / "link.txt").symlink_to(outside)
        with self.assertRaises(ValueError):
            repo.snapshot(self.workspace, ["link.txt"])
        source = repo.snapshot(self.workspace, ["source.txt"], {"source.txt": [[1, 1]]})
        self.assertEqual(source["source.txt"]["ranges"][0]["source"], "before\n")

    def test_provider_runs_in_scratch_without_tracker_credentials(self):
        audit = self.root / "audit/fake"
        program = """import os,json
assert 'JIRA_API_TOKEN' not in os.environ
assert 'LINEAR_API_KEY' not in os.environ
print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':json.dumps({'summary':'verified'})}}))
"""
        with patch.object(repo, "provider_command", return_value=[sys.executable, "-c", program]), \
                patch.dict(os.environ, {"JIRA_API_TOKEN": "must-not-leak", "LINEAR_API_KEY": "must-not-leak"}):
            result = repo.call_provider({"provider": "codex"}, {"summary": {"type": "string"}}, "synthetic", audit)
        self.assertEqual(result, {"summary": "verified"})
        self.assertNotIn("must-not-leak", audit.with_suffix(".stdout.jsonl").read_text())

    def test_changed_profile_or_foreign_workspace_cannot_run_effects(self):
        path = self.root / "profile.json"
        raw = json.dumps({"workspace_root": str(self.root / "elsewhere")}).encode()
        path.write_bytes(raw)
        request = {"workspace": str(self.workspace), "profile_revision": repo.digest(raw), "operation": "seed"}
        with self.assertRaisesRegex(ValueError, "outside enrolled root"):
            repo.dispatch(path, request)
        request["profile_revision"] = "stale"
        with self.assertRaisesRegex(ValueError, "revision changed"):
            repo.dispatch(path, request)


if __name__ == "__main__":
    unittest.main()
