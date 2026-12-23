"""Exercise the actual remote worker against a fake GitLab and service, offline."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

source = Path(__file__).resolve().parents[1] / "Packages/StudioKit/Sources/Environments/gitlab_release.py"
spec = importlib.util.spec_from_file_location("worker", source)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)
old, new, other = ("sha256:" + letter * 64 for letter in "abc")


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home = Path(temp.name)
        root = home / ".config/ai-studio/releases"
        root.mkdir(parents=True, mode=0o700)
        profile = dict(gitlab="https://gitlab.invalid", project=42, repository=8, environment="test",
                       service="demo", ref="deploy-v1", job="deploy", status="https://demo.invalid/status",
                       rollbackSafe=True, compareAndSwap=True)
        for suffix, value in (("json", json.dumps(profile)), ("token", "dummy")):
            path = root / ("demo." + suffix)
            path.write_text(value)
            path.chmod(0o600)
        self.live = dict(tag="v1", digest=old, healthy=True)
        self.posts = []
        self.failure = ""
        for mock in (patch.object(Path, "home", return_value=home), patch.object(worker, "request", self.request),
                     patch.object(worker.time, "sleep"), patch("builtins.print")):
            mock.start()
            self.addCleanup(mock.stop)
        plan = dict(profile="demo", target="v2")
        self.job = worker.Release(plan)
        plan["snapshot"] = self.job.snapshot()
        self.assertFalse(self.posts)

    def request(self, url, token=None, body=None):
        if url == "https://demo.invalid/status":
            self.assertIsNone(token)
            return self.live.copy()
        self.assertEqual(token, "dummy")
        path = url.split("/projects/42")[1]
        if path == "":
            return dict(id=42, path_with_namespace="demo/api", jobs_enabled=True)
        if path.startswith("/registry/repositories/8/tags/"):
            return dict(digest={"v1": old, "v2": new}[path.split("/")[-1]])
        if path == "/repository/tags/deploy-v1":
            return dict(protected=True, commit=dict(id="fixed"))
        if path.startswith("/pipelines?"):
            return [42] if self.failure == "busy" else []
        if path == "/pipeline":
            args = {pair["key"]: pair["value"] for pair in body["variables"]}
            self.assertEqual(args["AIS_EXPECTED_DIGEST"], self.live["digest"])
            self.posts.append(args["AIS_DIGEST"])
            if self.failure == "lost":
                raise worker.Stop("lost response")
            if self.failure != "unchanged":
                self.live = dict(tag=args["AIS_TAG"], digest=args["AIS_DIGEST"],
                                 healthy=not self.failure or (len(self.posts) == 2 and self.failure != "rollback"))
            if self.failure == "drift":
                self.live["digest"] = other
            return dict(id=len(self.posts), web_url="https://gitlab.invalid/p")
        if path.endswith("/jobs?per_page=100"):
            return [dict(name="deploy", id=51, status="success")]
        if path == "/pipelines/" + str(len(self.posts)):
            return dict(id=len(self.posts), sha="fixed", status="failed" if self.failure == "unchanged" else "success")
        self.fail(path)

    def test_success(self):
        self.assertEqual(self.job.run(), 0)
        self.assertEqual(self.posts, [new])

    def test_rollback(self):
        self.failure = "health"
        self.assertEqual(self.job.run(), 20)
        self.assertEqual(self.posts, [new, old])
        self.assertTrue(self.live["healthy"])

    def test_rollback_failure(self):
        self.failure = "rollback"
        self.assertEqual(self.job.run(), 21)
        self.assertEqual(self.posts, [new, old])

    def test_failed_pipeline_without_change(self):
        self.failure = "unchanged"
        self.assertEqual(self.job.run(), 22)
        self.assertEqual(self.posts, [new])

    def test_ambiguous_post(self):
        self.failure = "lost"
        with self.assertRaises(worker.Stop):
            self.job.run()
        self.assertEqual(self.posts, [new])

    def test_external_change(self):
        self.failure = "drift"
        with self.assertRaises(worker.Stop):
            self.job.run()
        self.assertEqual(self.posts, [new])

    def test_stale_snapshot(self):
        self.job.plan["snapshot"]["config"] = "changed"
        with self.assertRaises(worker.Stop):
            self.job.run()
        self.assertFalse(self.posts)

    def test_busy(self):
        self.failure = "busy"
        with self.assertRaises(worker.Stop):
            self.job.run()
        self.assertFalse(self.posts)

    def test_no_retry_of_post_but_retry_reads(self):
        with patch.object(worker, "request", original_request), patch.object(worker, "build_opener") as client:
            client.return_value.open.side_effect = OSError("offline")
            with self.assertRaises(worker.Stop):
                worker.request("https://gitlab.invalid/pipeline", "dummy", {"ref": "ci"})
            self.assertEqual(client.return_value.open.call_count, 1)
            with self.assertRaises(worker.Stop):
                worker.request("https://gitlab.invalid/pipelines/1", "dummy")
            self.assertEqual(client.return_value.open.call_count, 4)


original_request = worker.request

if __name__ == "__main__":
    unittest.main()
