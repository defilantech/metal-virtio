#!/bin/bash
# Stage the build context (patched llama.cpp without .git/builds, plus mtlv) and build the image
# with container (the metal-gpu fork works too; the build itself needs no GPU).
# Usage: k8s/image/build.sh [tag]   (default: llmkube-llama-mtlv:dev)
set -euo pipefail
cd "$(dirname "$0")/../.."
TAG=${1:-llmkube-llama-mtlv:dev}
CONTAINER=${CONTAINER:-container}
CTX=$(mktemp -d)
trap 'rm -rf "$CTX"' EXIT
rsync -a --exclude .git --exclude '/llama.cpp/build*' --exclude '*.gguf' poc/llama.cpp "$CTX/"
rsync -a --exclude 'smoke' poc/mtlv "$CTX/"
rsync -a --exclude 'metal-smi' poc/tools "$CTX/"
cp k8s/image/Dockerfile "$CTX/Dockerfile"
# TARGET=test builds the test image (llama-simple, test-backend-ops) instead of the runtime one.
"$CONTAINER" build --cpus "${BUILD_CPUS:-8}" --memory "${BUILD_MEMORY:-16g}" ${TARGET:+--target "$TARGET"} -t "$TAG" "$CTX"
