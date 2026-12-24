"""Server-side GitLab and GitHub Actions releases. Tokens stay on the SSH host."""
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time
from urllib.parse import quote, urlsplit
from urllib.request import build_opener, HTTPRedirectHandler, Request


class Stop(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Stop(reason)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def request(url, token=None, body=None, github=False):
    parts = urlsplit(url)
    require(parts.scheme == "https" and parts.hostname and not parts.username, "HTTPS required")
    headers = {"Accept": "application/json", "Cache-Control": "no-cache"}
    if github:
        require(parts.netloc == "api.github.com", "Invalid GitHub API host")
        headers.update({"Authorization": "Bearer " + token, "Accept": "application/vnd.github+json",
                        "X-GitHub-Api-Version": "2026-03-10"})
    elif token:
        headers["PRIVATE-TOKEN"] = token
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = Request(url, data=data, headers=headers)
    # A POST with a lost reply must never be repeated.
    for attempt in range(3):
        try:
            with build_opener(NoRedirect).open(req, timeout=8) as response:
                return json.loads(response.read(4_000_000))
        except (OSError, ValueError):
            if body is not None or attempt == 2:
                raise Stop("No reliable response from " + parts.hostname)
            time.sleep(2)


def valid_name(value):
    return isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}", value)


class Release:
    def __init__(self, plan):
        self.plan = plan
        name = plan["profile"]
        require(valid_name(name) and valid_name(plan["target"]), "Invalid profile or target tag")
        root = Path.home() / ".config/ai-studio/releases"
        profile = root / (name + ".json")
        secret = root / (name + ".token")
        require(profile.is_file() and secret.is_file(), "Missing release profile or token file")
        for path in (root, profile, secret):
            info = path.stat()
            require(not path.is_symlink() and info.st_uid == os.getuid() and not info.st_mode & 0o077,
                    "Profile directory must be private (0700), files 0600")
        self.token = secret.read_text().strip()
        require(self.token and "\n" not in self.token, "Invalid token file")
        raw = profile.read_bytes()
        self.config = hashlib.sha256(raw).hexdigest()
        self.p = p = json.loads(raw)
        require(p["rollbackSafe"] is True and p["compareAndSwap"] is True, "Unsafe rollback or missing CI guard")
        require(all(valid_name(p[key]) for key in ("service", "environment", "ref")), "Invalid profile fields")
        require(plan.get("provider", "gitlab") == p.get("provider", "gitlab"), "Wrong release provider")
        if isinstance(self, GitHubRelease):
            owner, repo = p["project"].split("/")
            require(all(valid_name(v) for v in (owner, repo, p["workflow"], p["job"])), "Invalid GitHub profile")
            require(all(valid_name(v) for v in p["package"].split("/")), "Invalid GHCR package")
            self.base = "https://api.github.com/repos/" + p["project"]
        else:
            self.base = p["gitlab"].rstrip("/") + "/api/v4/projects/" + str(int(p["project"]))
        self.lock = root / (hashlib.sha256((self.base + "/" + p["environment"]).encode()).hexdigest() + ".lock")

    def api(self, path, body=None):
        return request(self.base + path, self.token, body)

    def digest(self, tag):
        require(valid_name(tag), "Invalid version tag")
        value = self.api("/registry/repositories/%d/tags/%s" % (int(self.p["repository"]), tag))["digest"]
        require(re.fullmatch("sha256:[0-9a-f]{64}", value), "Unavailable image digest")
        return value

    def live(self):
        value = request(self.p["status"])
        require(valid_name(value["tag"]) and isinstance(value["healthy"], bool)
                and re.fullmatch("sha256:[0-9a-f]{64}", value["digest"]), "Invalid service status")
        return value

    def idle(self):
        for scope in ("running", "pending"):
            require(not self.api("/pipelines?scope=" + scope + "&per_page=1"), "Project pipeline still active")

    def snapshot(self):
        p = self.p
        current = self.live()
        require(current["healthy"], "Initial service is unhealthy")
        old, new = current["tag"], self.plan["target"]
        before, after = self.digest(old), self.digest(new)
        require(before == current["digest"] and before != after, "Stale rollback tag or identical images")
        ref = self.api("/repository/tags/" + p["ref"])
        require(ref["protected"] is True, "CI tag must be protected")
        project = self.api("")
        enabled = project.get("builds_access_level") in ("enabled", "private") if "builds_access_level" in project else project.get("jobs_enabled")
        require(enabled and project["id"] == int(p["project"]), "CI unavailable")
        self.idle()
        return dict(project=project["path_with_namespace"], service=p["service"], environment=p["environment"],
                    previous=old, oldDigest=before, newDigest=after, config=self.config, commit=ref["commit"]["id"])

    def pipeline(self, expected, target, tag):
        p = self.p
        self.idle()
        require(self.digest(tag) == target and self.live()["digest"] == expected, "Environment or image changed")
        ref = self.api("/repository/tags/" + p["ref"])
        require(ref["protected"] is True and ref["commit"]["id"] == self.plan["snapshot"]["commit"],
                "CI tag protection or revision changed")
        variables = dict(AIS_SERVICE=p["service"], AIS_ENVIRONMENT=p["environment"], AIS_TAG=tag,
                         AIS_DIGEST=target, AIS_EXPECTED_DIGEST=expected)
        body = dict(ref=p["ref"], variables=[dict(key=k, value=v) for k, v in variables.items()])
        print("Requesting", tag, target, "for", p["service"], p["environment"])
        created = self.api("/pipeline", body)
        number = int(created["id"])
        print("Pipeline", number, created["web_url"])
        path = "/pipelines/" + str(number)
        deadline = time.monotonic() + 1200
        while time.monotonic() < deadline:
            result = self.api(path)
            require(result["id"] == number and result["sha"] == self.plan["snapshot"]["commit"], "CI revision mismatch")
            status = result["status"]
            if status in ("success", "failed", "canceled", "skipped"):
                print("Pipeline", number, status)
                jobs = self.api(path + "/jobs?per_page=100")
                matches = [j for j in jobs if j["name"] == p["job"]]
                require(len(matches) == 1, "Cannot identify deployment job")
                print("Deployment job", matches[0]["id"], matches[0]["status"])
                return status == "success" and matches[0]["status"] == "success"
            require(status != "manual", "Manual action required")
            time.sleep(10)
        raise Stop("Pipeline timeout")

    def check(self, target, previous):
        for attempt in range(6):
            current = self.live()
            require(current["digest"] in (target, previous), "Another version is active")
            if current["digest"] == target and current["healthy"]:
                print("Healthy", current["tag"], target)
                return True
            if attempt < 5:
                time.sleep(10)
        return False

    def run(self):
        with self.lock.open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            s = self.snapshot()
            require(self.plan["snapshot"] == s, "Release inputs changed")
            before, after = s["oldDigest"], s["newDigest"]
            print("Baseline", s["previous"], before)
            if self.pipeline(before, after, self.plan["target"]) and self.check(after, before):
                return 0
            current = self.live()
            if current["digest"] == before and current["healthy"]:
                print("Previous version still active")
                return 22
            require(current["digest"] == after, "Unconfirmed deployment, rollback blocked")
            print("Restoring", s["previous"])
            if self.pipeline(after, before, s["previous"]) and self.check(before, after):
                return 20
            return 21


class GitHubRelease(Release):
    def api(self, path, body=None):
        return request(self.base + path, self.token, body, github=True)

    def digest(self, tag):
        require(valid_name(tag), "Invalid version tag")
        owner = self.p["project"].split("/")[0]
        scope = "orgs" if self.p["ownerType"] == "organization" else "users"
        package = quote(self.p["package"], safe="")
        url = f"https://api.github.com/{scope}/{owner}/packages/container/{package}/versions"
        for page in range(1, 11):
            versions = request(f"{url}?per_page=100&page={page}", self.token, github=True)
            for version in versions:
                if tag in version["metadata"]["container"]["tags"]:
                    require(re.fullmatch(r"sha256:[0-9a-f]{64}", version["name"]), "Invalid image digest")
                    return version["name"]
            if len(versions) < 100:
                break
        raise Stop("GHCR tag not found in latest 1000 versions")

    def revision(self):
        p = self.p
        branch = self.api("/branches/" + p["ref"])
        require(branch["protected"] is True and branch["name"] == p["ref"], "Protected branch required")
        workflow = self.api("/actions/workflows/" + p["workflow"])
        require(workflow["state"] == "active" and workflow["path"] == ".github/workflows/" + p["workflow"],
                "Workflow unavailable")
        runs = self.api("/actions/workflows/%d/runs?per_page=100" % workflow["id"])
        require(all(r["status"] == "completed" for r in runs["workflow_runs"]), "Workflow still active")
        return branch["commit"]["sha"], workflow["id"]

    def snapshot(self):
        p = self.p
        project = self.api("")
        require(project["full_name"] == p["project"] and not project["archived"], "Wrong or archived repository")
        require(p["ownerType"] in ("organization", "user") and
                project["owner"]["type"].lower() == p["ownerType"], "Wrong GitHub owner type")
        commit, _ = self.revision()
        current = self.live()
        require(current["healthy"], "Initial service is unhealthy")
        before, after = self.digest(current["tag"]), self.digest(self.plan["target"])
        require(before == current["digest"] and before != after, "Stale rollback tag or identical images")
        return dict(project=p["project"], service=p["service"], environment=p["environment"],
                    previous=current["tag"], oldDigest=before, newDigest=after, config=self.config, commit=commit)

    def pipeline(self, expected, target, tag):
        p = self.p
        require(self.digest(tag) == target and self.live()["digest"] == expected, "Environment or image changed")
        commit, workflow = self.revision()
        require(commit == self.plan["snapshot"]["commit"], "Workflow revision changed")
        inputs = dict(AIS_SERVICE=p["service"], AIS_ENVIRONMENT=p["environment"], AIS_TAG=tag,
                      AIS_DIGEST=target, AIS_EXPECTED_DIGEST=expected, AIS_COMMIT=commit)
        reply = self.api(f"/actions/workflows/{workflow}/dispatches", dict(ref=p["ref"], inputs=inputs))
        number = reply.get("workflow_run_id")
        require(type(number) is int and number > 0, "Unconfirmed workflow dispatch")
        path = f"/actions/runs/{number}"
        deadline = time.monotonic() + 1800
        while time.monotonic() < deadline:
            run = self.api(path)
            require(run["id"] == number and run["workflow_id"] == workflow and run["head_sha"] == commit
                    and run["event"] == "workflow_dispatch" and run["run_attempt"] == 1, "Unexpected workflow run")
            if run["status"] == "completed":
                jobs = self.api(path + "/jobs?per_page=100")
                matches = [j for j in jobs["jobs"] if j["name"] == p["job"]]
                require(jobs["total_count"] <= 100 and len(matches) == 1, "Cannot identify deployment job")
                print("GitHub Actions", number, run["conclusion"])
                return run["conclusion"] == "success" and matches[0]["conclusion"] == "success"
            time.sleep(10)
        raise Stop("Workflow timeout")


def main():
    try:
        plan = json.loads(base64.b64decode(sys.argv[2]))
        provider = plan.get("provider", "gitlab")
        require(provider in ("github", "gitlab"), "Invalid release provider")
        job = (GitHubRelease if provider == "github" else Release)(plan)
        if sys.argv[1] == "inspect":
            print(json.dumps(job.snapshot()))
            return 0
        require(sys.argv[1] == "run", "Invalid mode")
        return job.run()
    except Stop as error:
        print("Release:", error)
    except BlockingIOError:
        print("Release: Another release holds the environment lock")
    except Exception as error:
        print("Release: Check server profile and API responses:", type(error).__name__)
    return 23


if __name__ == "__main__":
    sys.exit(main())
