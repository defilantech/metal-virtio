#!/bin/bash
# Build a Linux arm64 container image with Python mlx (Metal backend via metal-cpp) and mlx-lm.
# Run on macOS from the repo root after poc/mtlcpp/setup.sh and poc/mlx/build-mac.sh.
#
# Usage:
#   poc/mlx/build-image.sh [tag]          (default tag: metal-virtio-mlx:dev)
#
# Environment overrides:
#   BUILDER=container|docker              container builder CLI (default: container)
#   INSTALL_MLX_LM=1|0                    also install mlx-lm (default: 1)
set -euo pipefail
cd "$(dirname "$0")/../.."

TAG=${1:-metal-virtio-mlx:dev}
BUILDER=${BUILDER:-container}
INSTALL_MLX_LM=${INSTALL_MLX_LM:-1}

M=vm/mlx
[ -d poc/mtlcpp/metal-cpp ] || { echo "missing poc/mtlcpp/metal-cpp: run poc/mtlcpp/setup.sh first" >&2; exit 1; }
[ -f "$M/mlx.metallib" ] || { echo "missing $M/mlx.metallib: run poc/mlx/build-mac.sh first" >&2; exit 1; }
[ -d "$M/src" ] || { echo "missing $M/src: run poc/mlx/build-mac.sh first" >&2; exit 1; }
[ -d "$M/build-mac/_deps" ] || { echo "missing $M/build-mac/_deps: run poc/mlx/build-mac.sh first" >&2; exit 1; }
[ -d "$M/build-mac/mlx/backend/metal/jit" ] || { echo "missing JIT sources: run poc/mlx/build-mac.sh first" >&2; exit 1; }

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/poc/mtlcpp" "$STAGE/poc/mtlv" "$STAGE/mlx-deps"
cp -a poc/mtlcpp/Makefile poc/mtlcpp/include poc/mtlcpp/runtime poc/mtlcpp/metal-cpp "$STAGE/poc/mtlcpp/"
cp poc/mtlv/mtlv_proto.h "$STAGE/poc/mtlv/"
# Exclude .git from staged trees to keep build context lean.
rm -rf "$STAGE/poc/mtlcpp/metal-cpp/.git"

cp -a "$M/src" "$STAGE/mlx-src"
rm -rf "$STAGE/mlx-src/.git"

for d in fmt-src json-src gguflib-src; do
    cp -a "$M/build-mac/_deps/$d" "$STAGE/mlx-deps/$d"
    rm -rf "$STAGE/mlx-deps/$d/.git"
done
cp -a "$M/build-mac/mlx/backend/metal/jit" "$STAGE/mlx-jit"
cp "$M/mlx.metallib" "$STAGE/mlx.metallib"
cp poc/mlx/Dockerfile poc/mlx/build-python-guest.sh poc/mlx/test_python_mlx.py "$STAGE/"

echo "Building $TAG with $BUILDER (INSTALL_MLX_LM=$INSTALL_MLX_LM)..."
"$BUILDER" build --platform linux/arm64 \
    --build-arg "INSTALL_MLX_LM=${INSTALL_MLX_LM}" \
    -t "$TAG" \
    "$STAGE"
