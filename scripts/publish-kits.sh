#!/bin/bash
# Publishes AI Studio's sbx kits (kits/) to Docker Hub from this Mac, built for arm64 and amd64 with Docker
# Desktop's builder, so a project's sandbox downloads them built instead of building them in sbx's builder. Each is
# tagged with the hash of its files (scripts/kit-tag.py), which AI Studio computes from the copy it carries, and
# :latest; a kit whose tag is published already is skipped.
#
#   docker login -u rtm00            # once, with a Docker Hub access token that may push (Read & Write)
#   bash scripts/publish-kits.sh     # every kit; or name some: bash scripts/publish-kits.sh go node
#
# KIT_REGISTRY overrides where they go (docker.io/rtm00).
set -euo pipefail
cd "$(dirname "$0")/.."
registry="${KIT_REGISTRY:-docker.io/rtm00}"
command -v docker >/dev/null || { echo "Docker Desktop's docker isn't on the PATH." >&2; exit 1; }
docker buildx version >/dev/null || { echo "docker buildx isn't available." >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker Desktop isn't running." >&2; exit 1; }

if [ $# -gt 0 ]; then kits=("$@"); else kits=($(ls kits)); fi
failed=()
for kit in "${kits[@]}"; do
    [ -f "kits/$kit/$kit.yaml" ] || { echo "No kit $kit in kits/." >&2; failed+=("$kit"); continue; }
    tag="$(python3 scripts/kit-tag.py "$kit")"
    image="$registry/ai-studio-$kit"
    if docker buildx imagetools inspect "$image:$tag" >/dev/null 2>&1; then
        echo "== $kit $tag is published already."
        continue
    fi
    echo "== $kit → $image:$tag"
    if ! docker buildx build "kits/$kit" -f "kits/$kit/$kit.yaml" \
        --platform linux/arm64,linux/amd64 \
        -t "$image:$tag" -t "$image:latest" \
        --push; then
        failed+=("$kit")
    fi
done
if [ ${#failed[@]} -gt 0 ]; then echo "Not published: ${failed[*]}" >&2; exit 1; fi
echo "Done."
