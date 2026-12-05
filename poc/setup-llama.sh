#!/bin/bash
# Recreate the two llama.cpp trees used by the POC at the pinned commit:
#   poc/llama.cpp         + llama.cpp-mtlv.patch (Linux Metal backend over mtlv), built in the guest
#   poc/llama.cpp-native  pristine, built on the macOS host as the native baseline
set -euo pipefail
cd "$(dirname "$0")"
BASE=$(cat LLAMA_CPP_BASE_COMMIT)

fetch() {
  local dir=$1
  if [ -d "$dir/.git" ]; then echo "$dir exists, skipping"; return 1; fi
  git init -q "$dir"
  git -C "$dir" remote add origin https://github.com/ggml-org/llama.cpp
  git -C "$dir" fetch -q --depth 1 origin "$BASE"
  git -C "$dir" checkout -q FETCH_HEAD
}

if fetch llama.cpp; then
  git -C llama.cpp apply ../llama.cpp-mtlv.patch
  echo "llama.cpp @ ${BASE:0:10} + mtlv patch ready (build in the guest with poc/build-guest.sh)"
fi

# SKIP_NATIVE=1 (CI) skips the native tree, which only the macOS baseline uses.
if [ "${SKIP_NATIVE:-0}" != 1 ] && fetch llama.cpp-native; then
  echo "llama.cpp-native @ ${BASE:0:10} ready; build on the host with:"
  echo "  cmake -S llama.cpp-native -B llama.cpp-native/build -DGGML_METAL=ON -DLLAMA_CURL=OFF -DCMAKE_BUILD_TYPE=Release"
  echo "  cmake --build llama.cpp-native/build -j --target llama-bench llama-simple test-backend-ops"
fi
