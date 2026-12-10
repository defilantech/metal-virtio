#!/bin/bash
# Build llama.cpp with the Linux Metal (mtlv) backend inside the spike VM. THROWAWAY POC.
# Run in the guest: /mnt/spike/poc/build-guest.sh [targets...]
set -euo pipefail
SRC=/mnt/spike/poc/llama.cpp
BUILD=${BUILD:-$HOME/llama-build}
# llama-cli only exists with LLAMA_BUILD_SERVER=ON; naming it here stopped the build after llama-bench.
TARGETS=${*:-llama-bench llama-simple test-backend-ops}
cmake -S "$SRC" -B "$BUILD" -DGGML_METAL=ON -DLLAMA_CURL=OFF -DCMAKE_BUILD_TYPE=Release \
      -DLLAMA_BUILD_SERVER=OFF -DGGML_NATIVE=ON 2>&1 | grep -iE "metal|error|warning" || true
cmake --build "$BUILD" -j"$(nproc)" --target $TARGETS 2>&1 | grep -E "error|Error|warning: unused|Built target" || true
ls -la "$BUILD/bin/llama-bench" "$BUILD/bin/llama-simple" "$BUILD/bin/test-backend-ops" 2>/dev/null || true
