#!/bin/bash
# Live checks in a disposable local sandbox. No project directory is mounted.
set -euo pipefail
cd "$(dirname "$0")/.."
name="studio-check-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
sbx --no-input create --name "$name" shell
trap 'sbx --no-input rm --force "$name"' EXIT
export STUDIO_DOCKER_LIVE="$name" STUDIO_SBX_SANDBOX="$name"
export SANDBOX_LIVE_NAME="$name" SANDBOX_LIVE_FOLDER=/tmp/studio-probe
sbx --no-input exec "$name" sh -ec '
    docker compose version
    git init -q /tmp/studio-probe
    python3 -m pip install --disable-pip-version-check --quiet --target "$(python3 -m site --user-site)" debugpy==1.8.22
    python3 -c "import debugpy"
'
# Run the idle check alone so other exec sessions cannot keep the service alive.
swift test --package-path Packages/StudioKit --filter composeSurvivesIdleAndServesThroughSandboxForward
swift test --package-path Packages/StudioKit --skip-build \
    --filter 'attachesToGoInsideDockerSandbox|stopInTheSandbox|LiveSandboxDebugTests|aRealSandboxRunsListsReadsAndWrites|aLargeFileGoesIntoTheSandboxWhole|sandboxFileFramingRejectsClippedPayloads'
# A stopped sandbox must still expose its workspace and restart-enabled Compose services.
sbx --no-input exec "$name" sh -ec '
    mkdir -p "$HOME/recovery/site"
    cd "$HOME/recovery"
    echo restored >site/index.html
    cat >compose.yaml <<YAML
services:
  probe:
    image: python:3.12-slim
    restart: unless-stopped
    command: ["python", "-m", "http.server", "8000", "--directory", "/site"]
    volumes: ["./site:/site:ro"]
    ports: ["127.0.0.1:18088:8000"]
YAML
    docker compose up -d
    curl -fsS --retry 15 --retry-all-errors --retry-delay 1 http://127.0.0.1:18088/ | grep -x restored
'
sbx --no-input stop "$name"
sbx --no-input exec "$name" sh -ec '
    cd "$HOME/recovery"
    test -f site/index.html
    curl -fsS --retry 30 --retry-all-errors --retry-delay 1 http://127.0.0.1:18088/ | grep -x restored
    docker compose down
'
