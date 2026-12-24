"""Offline contract tests for the worker shipped to SSH hosts."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Packages/StudioKit/Sources/Environments"))
import gitlab_release as worker


class GitHubTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        root = Path(home.name) / ".config/ai-studio/releases"
        root.mkdir(parents=True, mode=0o700)
        profile = dict(provider="github", project="demo/api", package="api", ownerType="organization",
                       ref="main", workflow="deploy.yml", job="deploy", service="api", environment="test",
                       status="https://example.invalid/status", compareAndSwap=True, rollbackSafe=True)
        for ext, value in [("json", json.dumps(profile)), ("token", "dummy")]:
            path = root / ("test." + ext)
            path.write_text(value)
            path.chmod(0o600)
        self.images = {"v1": "sha256:" + "a" * 64, "v2": "sha256:" + "b" * 64}
        self.active = "v1"
        self.commit = "1" * 40
        self.posts = []
        self.failed_run = False
        self.wrong = False
        for mock in (patch.object(Path, "home", return_value=Path(home.name)),
                     patch.object(worker, "request", side_effect=self.reply),
                     patch.object(worker.time, "sleep")):
            mock.start()
            self.addCleanup(mock.stop)
        self.plan = dict(provider="github", profile="test", target="v2")
        self.job = worker.GitHubRelease(self.plan)
        self.plan["snapshot"] = self.job.snapshot()
        self.assertEqual(self.posts, [])

    def reply(self, url, token=None, body=None, github=False):
        if url == "https://example.invalid/status":
            self.assertIsNone(token)
            return dict(tag=self.active, digest=self.images[self.active], healthy=True)
        self.assertTrue(github and token == "dummy" and url.startswith("https://api.github.com/"))
        if "/packages/container/api/versions?" in url:
            return [dict(name=d, metadata=dict(container=dict(tags=[t]))) for t, d in self.images.items()]
        path = url.removeprefix("https://api.github.com/repos/demo/api")
        if path == "":
            return dict(full_name="demo/api", owner=dict(type="Organization"), archived=False)
        if path == "/branches/main":
            return dict(name="main", protected=True, commit=dict(sha=self.commit))
        if path == "/actions/workflows/deploy.yml":
            return dict(id=9, state="active", path=".github/workflows/deploy.yml")
        if path == "/actions/workflows/9/runs?per_page=100":
            return dict(workflow_runs=[])
        if path == "/actions/workflows/9/dispatches":
            inputs = body["inputs"]
            self.assertEqual(inputs["AIS_EXPECTED_DIGEST"], self.images[self.active])
            self.assertEqual(inputs["AIS_COMMIT"], self.commit)
            self.active = inputs["AIS_TAG"]
            self.posts.append(self.active)
            return dict(workflow_run_id=100 + len(self.posts))
        number = 100 + len(self.posts)
        if path == f"/actions/runs/{number}":
            return dict(id=number, workflow_id=9, head_sha="different" if self.wrong else self.commit,
                        run_attempt=1, event="workflow_dispatch", status="completed",
                        conclusion="failure" if self.failed_run and self.active == "v2" else "success")
        if path == f"/actions/runs/{number}/jobs?per_page=100":
            return dict(total_count=1, jobs=[dict(name="deploy", conclusion="success")])
        raise AssertionError(path)

    def test_success(self):
        self.assertEqual(self.job.run(), 0)
        self.assertEqual(self.posts, ["v2"])

    def test_rollback(self):
        self.failed_run = True
        self.assertEqual(self.job.run(), 20)
        self.assertEqual(self.posts, ["v2", "v1"])

    def test_changed_branch(self):
        self.commit = "2" * 40
        with self.assertRaises(worker.Stop):
            self.job.run()
        self.assertFalse(self.posts)

    def test_wrong_run_never_retried(self):
        self.wrong = True
        with self.assertRaises(worker.Stop):
            self.job.run()
        self.assertEqual(self.posts, ["v2"])

    def test_provider_mismatch(self):
        with self.assertRaises(worker.Stop):
            worker.Release(dict(profile="test", target="v2"))


if __name__ == "__main__":
    unittest.main()
