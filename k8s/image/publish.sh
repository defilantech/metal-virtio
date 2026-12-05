#!/bin/bash
# Push the llama.cpp image to ghcr.io/defilantech, tagged with the llama.cpp commit it was built from.
# A maintainer step: it needs a GitHub login with the write:packages scope
# (`gh auth refresh -s write:packages` adds it).
# Usage: k8s/image/publish.sh [local-tag]   (default: llmkube-llama-mtlv:dev, what build.sh makes)
set -euo pipefail
cd "$(dirname "$0")/../.."
LOCAL=${1:-llmkube-llama-mtlv:dev}
# Set CONTAINER to the patched build's CLI (e.g. ~/container/bin/container) if that is what's running.
CONTAINER=${CONTAINER:-container}
COMMIT=$(cut -c1-7 poc/LLAMA_CPP_BASE_COMMIT)
REMOTE=ghcr.io/defilantech/llmkube-llama-mtlv:$COMMIT

main() {
    command -v gh > /dev/null || { echo "needs gh" >&2; return 1; }
    "$CONTAINER" image inspect "$LOCAL" > /dev/null || { echo "no local image $LOCAL; run k8s/image/build.sh first" >&2; return 1; }
    gh auth token | "$CONTAINER" registry login --username "$(gh api user -q .login)" --password-stdin ghcr.io
    "$CONTAINER" image tag "$LOCAL" "$REMOTE"
    "$CONTAINER" image push "$REMOTE"
    echo "pushed $REMOTE"
    echo "new packages start private: make it public under the package's settings on github.com/orgs/defilantech/packages"
}
main
