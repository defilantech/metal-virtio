#!/bin/bash
# Fetch Apple's metal-cpp at a pinned commit into poc/mtlcpp/metal-cpp (not vendored, not modified).
set -euo pipefail
cd "$(dirname "$0")"
REPO=https://github.com/apple/metal-cpp.git
COMMIT=8cdde68ae36a636c84cbb48ebcbc8f3b60251ea0  # metal-cpp for macOS 27.0.1 / iOS 27.0.1
if [ ! -d metal-cpp/.git ]; then git clone -q "$REPO" metal-cpp; fi
git -C metal-cpp fetch -q origin
git -C metal-cpp checkout -q "$COMMIT"
git -C metal-cpp status --short | grep -q . && { echo "metal-cpp has local changes; it must stay unmodified" >&2; exit 1; }
echo "metal-cpp at $(git -C metal-cpp rev-parse --short HEAD)"
