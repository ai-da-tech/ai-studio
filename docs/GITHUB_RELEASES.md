# Scheduled GitHub Actions releases

Choose **Automations → New Automation → SSH server → GitHub release**. Select the server and enter the profile name, target image tag and time. Verify the repository, environment, current and target versions, digests and commit before confirming. The Mac can be offline when the job runs.

This action deploys a GHCR image through a workflow on GitHub.com. The workflow controls any publication of GitHub release notes or assets. AI Studio does not create tags or publish assets itself.

## SSH host

Use Python 3.9 or later and the same [scheduler and private file permissions](GITLAB_RELEASES.md#server-profile) as for GitLab. For a profile named `demo-test`, create a private directory `~/.config/ai-studio/releases` (0700) and two files owned by the SSH user (0600).

- `demo-test.token` contains a GitHub access token with repository and branch read access, Actions read and dispatch access and GHCR package read access. Use a dedicated account limited to the required repository and package. Never paste the token into AI Studio.
- `demo-test.json` contains the following non-secret configuration. Enable both safety flags only after reviewing the workflow and rollback behaviour.

```json
{
  "provider": "github",
  "project": "example/demo",
  "ownerType": "organization",
  "package": "demo",
  "workflow": "deploy.yml",
  "job": "deploy",
  "ref": "main",
  "service": "demo",
  "environment": "test",
  "status": "https://test.example.org/release-status",
  "compareAndSwap": true,
  "rollbackSafe": true
}
```

Use `user` for a personal repository. The GHCR package belongs to the repository owner. Both tags must be among its latest 1,000 versions. The HTTPS status endpoint must return uncached JSON with `tag`, `digest` (sha256) and boolean `healthy`, even when the new version is unhealthy.

## Workflow contract

Use an active workflow on the default branch and a protected deployment branch specified by `ref`. The branch name must contain only letters, digits, underscores, dots or hyphens. Configure six required string inputs for `workflow_dispatch` and a unique deployment job display name matching `job`. The run must contain at most 100 jobs.

- Check `AIS_COMMIT` against `github.sha` before making changes. Reject unexpected `AIS_SERVICE` or `AIS_ENVIRONMENT` values.
- Serialize all deployments to the environment. Inside that lock, compare the live digest with `AIS_EXPECTED_DIGEST` immediately before changing anything. Stop if they differ.
- Deploy the image pinned by `AIS_DIGEST`. Report `AIS_TAG` as its version. Apply the same checks to rollback.

Verification reads GitHub and service state without dispatching a workflow. Only launch confirms write access. The worker uses the [workflow dispatch response](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event) to follow the exact run for up to 30 minutes. If deployment fails and the new digest is confirmed live, it dispatches the same workflow with the previous image. If the result is uncertain, check Actions and the live service before retrying.

Run the offline contract tests with `python3 -B scripts/test-github-release.py`.
