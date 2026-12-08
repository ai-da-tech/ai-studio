#!/bin/bash
# Publishes AI Studio's sbx kits (kits/) to Docker Hub from this Mac, built for arm64 and amd64, so a project's sandbox
# downloads them built instead of building them in sbx's builder. Each is tagged with the hash of its files
# (scripts/kit-tag.py), which AI Studio computes from the copy it carries, and :latest; a kit whose tag is published
# already is skipped.
#
#   docker login -u rtm00            # once, with a Docker Hub access token that may push (Read & Write)
#   bash scripts/publish-kits.sh     # every kit; or name some: bash scripts/publish-kits.sh go node
#
# The build runs on AI Studio's own engine — its Lima machine "docker" (~/.ai-studio/lima), started if it is stopped
# and stopped again afterwards if this script started it — in a Buildx builder of its own ("ai-studio-kits",
# docker-container driver, as the engine's default builder can't build for two platforms at once). amd64 runs under
# Rosetta, which the machine is made with. Docker Desktop isn't needed.
#
#   KIT_ENGINE=current               # build on the docker context in use instead (Colima, Docker Desktop, …)
#   KIT_REGISTRY=…                   # where they go (docker.io/rtm00)
#   KIT_DRY_RUN=1                    # build for both platforms, published or not, and push nothing
set -euo pipefail
cd "$(dirname "$0")/.."
registry="${KIT_REGISTRY:-docker.io/rtm00}"
engine="${KIT_ENGINE:-ai-studio}"
builder=ai-studio-kits
tools="$HOME/Library/Application Support/AI Studio/tools"
# A tool AI Studio downloaded: tools/<name>/current names the version in use.
tool() { [ -f "$tools/$1/current" ] && echo "$tools/$1/$(cat "$tools/$1/current")/$2"; }

command -v docker >/dev/null || { echo "docker (the CLI) isn't on the PATH: brew install docker." >&2; exit 1; }
# Buildx: the CLI's plugin, or the one AI Studio downloads for itself, run on its own.
if docker buildx version >/dev/null 2>&1; then
    buildx() { docker buildx "$@"; }
elif standalone="$(tool docker-buildx docker-buildx)" && [ -x "$standalone" ]; then
    buildx() { "$standalone" "$@"; }
else
    echo "Buildx isn't available: install it (brew install docker-buildx), or let AI Studio download it." >&2; exit 1
fi

started=""
case "$engine" in
ai-studio)
    socket="$HOME/.ai-studio/lima/docker/sock/docker.sock"
    export DOCKER_HOST="unix://$socket"
    if ! docker info >/dev/null 2>&1; then
        limactl="$(tool lima bin/limactl || true)"
        [ -n "$limactl" ] && [ -x "$limactl" ] || { echo "AI Studio's Lima isn't downloaded: start its engine once from AI Studio's Containers." >&2; exit 1; }
        [ -d "$HOME/.ai-studio/lima/docker" ] || { echo "AI Studio's engine isn't made yet: start it once from AI Studio's Containers." >&2; exit 1; }
        echo "== Starting AI Studio's engine…"
        LIMA_HOME="$HOME/.ai-studio/lima" "$limactl" start --tty=false docker >/dev/null
        started="$limactl"
        docker info >/dev/null 2>&1 || { echo "AI Studio's engine doesn't answer at $socket." >&2; exit 1; }
    fi
    ;;
current)
    docker info >/dev/null 2>&1 || { echo "The docker context in use ($(docker context show)) doesn't answer." >&2; exit 1; }
    ;;
*) echo "KIT_ENGINE is ai-studio or current, not $engine." >&2; exit 1 ;;
esac

# Stops the kits' builder — its container restarts with the engine otherwise, holding memory — and the engine too
# if this script started it and nothing else runs on it.
finish() {
    docker ps -q --filter "name=^buildx_buildkit_$builder" 2>/dev/null | xargs docker stop >/dev/null 2>&1 || true
    [ -n "$started" ] || return 0
    if [ -z "$(docker ps --format '{{.Names}}' 2>/dev/null | grep -v "^buildx_buildkit_$builder")" ]; then
        echo "== Stopping AI Studio's engine, which this script started."
        LIMA_HOME="$HOME/.ai-studio/lima" "$started" stop docker >/dev/null 2>&1 || true
    fi
}
trap finish EXIT

# A builder of the kits' own on this engine, made anew when it was made on another engine. Its platforms are declared:
# BuildKit doesn't count Rosetta among them though the machine runs amd64 programs with it.
endpoint="${DOCKER_HOST:-$(docker context show)}"
if ! buildx inspect "$builder" 2>/dev/null | grep -q "Endpoint: *$endpoint$"; then
    buildx rm "$builder" >/dev/null 2>&1 || true
    buildx create --name "$builder" --driver docker-container --platform linux/arm64,linux/amd64 "$endpoint" >/dev/null
fi
buildx inspect "$builder" --bootstrap >/dev/null

if [ $# -gt 0 ]; then kits=("$@"); else kits=($(ls kits)); fi
failed=()
for kit in "${kits[@]}"; do
    [ -f "kits/$kit/$kit.yaml" ] || { echo "No kit $kit in kits/." >&2; failed+=("$kit"); continue; }
    tag="$(python3 scripts/kit-tag.py "$kit")"
    image="$registry/ai-studio-$kit"
    if [ "${KIT_DRY_RUN:-}" != 1 ] && buildx imagetools inspect "$image:$tag" >/dev/null 2>&1; then
        echo "== $kit $tag is published already."
        continue
    fi
    echo "== $kit → $image:$tag"
    output=(--push)
    [ "${KIT_DRY_RUN:-}" = 1 ] && output=()
    if ! buildx build --builder "$builder" "kits/$kit" -f "kits/$kit/$kit.yaml" \
        --platform linux/arm64,linux/amd64 \
        -t "$image:$tag" -t "$image:latest" \
        ${output[@]+"${output[@]}"}; then
        failed+=("$kit")
    fi
done
if [ ${#failed[@]} -gt 0 ]; then echo "Not published: ${failed[*]}" >&2; exit 1; fi
echo "Done."
