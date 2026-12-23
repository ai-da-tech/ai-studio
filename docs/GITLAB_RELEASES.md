# Scheduled GitLab releases

In **Automations → Scheduled Release**, select the SSH server and enter the name of a server profile and a target image tag. The AI Studio project groups the report. The profile determines the actual GitLab project and environment. Verify the GitLab path, environment, service, current tag, both image digests and CI revision before confirming. Reusing an old job requires a new target and verification.

The release runs on the SSH host with the Mac offline. The agent can inspect GitLab through MCP before scheduling. At execution time the worker uses GitLab REST directly. The first adapter supports a single container, a protected CI tag and a status endpoint that reports the deployed digest even during a failed health check.

## Server profile

The SSH account needs Python 3.9 or later, a trusted TLS connection to GitLab and the service, and either a persistent systemd user timer with lingering enabled or a working at queue with atd. The worker does not install dependencies or change login policy. The release does not use a waiting background process. A start more than ten minutes late is skipped.

A server administrator provisions a private directory `~/.config/ai-studio/releases` (0700) containing two regular files owned by the SSH user (0600). Example for profile `demo-test`:

- `demo-test.token` contains only the GitLab project access token. Limit access to the project and the intended environment. It needs API access to project metadata, protected tags, registry tags, pipeline creation, pipeline status and jobs. Never paste the value into AI Studio.
- `demo-test.json` contains non-secret policy. Example values below are illustrative.

```json
{
  "gitlab": "https://gitlab.example.org",
  "project": 42,
  "repository": 8,
  "service": "demo",
  "environment": "test",
  "ref": "release-ci-v1",
  "job": "deploy-test",
  "status": "https://test.example.org/release-status",
  "compareAndSwap": true,
  "rollbackSafe": true
}
```

The repository number is the GitLab container registry repository ID in that project. The status URL must return HTTP 200 with uncached JSON containing `tag`, `digest` (sha256 followed by a colon and 64 hex digits), and boolean `healthy`. An unreachable endpoint or unknown image identity requires investigation. A health failure with a confirmed new digest allows rollback.

## CI contract

Only enable the two policy flags after reviewing the deployment job and any migrations. They are operator attestations. The worker cannot prove how the CI script behaves. Keep the protected tag immutable. The API-triggered pipeline must run the named job automatically and accept these variables:

| Variable | CI responsibility |
| --- | --- |
| AIS_SERVICE, AIS_ENVIRONMENT | Match the allowlisted deployment target. Reject all other values. |
| AIS_EXPECTED_DIGEST | Inside a GitLab resource group shared by all deployers for the environment, compare the live digest immediately before mutation. Stop if it differs. |
| AIS_DIGEST, AIS_TAG | Deploy the pinned digest. Use the tag for reporting. |

Do not allow this pipeline to fan out to production, include manual gates, or perform irreversible migrations. The named job must be unique and visible in the first 100 jobs. The worker conservatively blocks on running or pending pipelines in the project. CI must still serialize deployments across servers. GitLab may restrict pipeline variables. Read-only verification cannot establish permission to create a pipeline.

## Execution and recovery

The worker rechecks the approved profile and image digests under a server lock. It sends a single pipeline creation request and records the pipeline ID and URL in the job log. It retries reads, polls the pipeline for up to 20 minutes, checks the deployment job and verifies the live digest and health up to six times. When a confirmed failure leaves the new image active it repeats the same guarded deployment with the original digest. It verifies the restored service before reporting rollback.

An ambiguous creation response, unknown version, unavailable API or manual job stops automation. Check the pipeline and live service before scheduling another run. A lost Mac connection does not interrupt the worker. After reconnecting, open the Feed or the server job log. The server timer can survive a restart before launch. A server crash during deployment requires reconciliation with GitLab.

For an offline rehearsal run `python3 -B scripts/test-gitlab-release.py`. A live rehearsal needs a dedicated test profile, a known baseline, a different approved image and a controlled unhealthy response for the test image only. Confirm the final digest independently in GitLab and on the service.
