#!/bin/bash
# The Mac half of MLX in the guest. build-guest.sh builds MLX in the Linux guest, but three of its
# inputs only Apple's Metal compiler can make, and check.sh compares the guest with MLX's native
# output. This builds MLX at poc/mlx/MLX_COMMIT on macOS, with mlx-linux.patch applied (the patch is
# inert on macOS), and records the native output.
#
# Run on the Mac from the repo root. Needs cmake and Xcode's Metal Toolchain
# (`xcodebuild -downloadComponent MetalToolchain`).
#   poc/mlx/build-mac.sh            MLX, the native programs, and native.txt
#   poc/mlx/build-mac.sh --model    also SmolLM2-360M (about 720 MB) and llm-native.txt
#
# Everything goes under vm/mlx/, which the guest sees read-only at /mnt/spike/vm/mlx/:
#   src/           MLX source with the patch; the guest builds from it
#   build-mac/     the macOS build: _deps/ (fmt, json, gguflib sources) and the generated JIT
#                  sources in mlx/backend/metal/jit/, both build-guest.sh inputs
#   mlx.metallib   build-guest.sh copies it next to the guest binaries
#   native/        mlx_check-native and mlx_llm-native, with mlx.metallib beside them
#   ref/           native.txt and llm-native.txt: host-only references for check.sh and repeat.sh
# The model goes to vm/models/SmolLM2-360M.
#
# Then, with the VM up (the guest needs: clang lld make cmake libblocksruntime-dev libc++-dev
# libc++abi-dev libopenblas-dev liblapacke-dev):
#   scripts/ssh.sh 'bash /mnt/spike/poc/mlx/build-guest.sh /mnt/spike/vm/mlx/src \
#     /mnt/spike/vm/mlx/build-mac/_deps /mnt/spike/vm/mlx/build-mac/mlx/backend/metal/jit ~/mlx-build'
#   poc/mtlcpp/check.sh 2           (or poc/mlx/repeat.sh 100)
set -euo pipefail
cd "$(dirname "$0")/../.."

# SmolLM2-360M (base), pinned: the revision and the SHA-256 of the files check.sh reads.
MODEL_REPO=HuggingFaceTB/SmolLM2-360M
MODEL_REV=f8027fd0eaeea54caa13c31d31b9fdc459c38b49
MODEL_SHA256_SAFETENSORS=7aaff6661428bed033abba9522bec81938678642cca3181fe752b6ca9e1e540f
MODEL_SHA256_CONFIG=34f7801487078de7e434e19162c497e5cc6ff397080e40e8586627cb68a5168a
# The token ids check.sh feeds mlx_llm (a short prompt), and the number of steps.
LLM_ARGS="32 504 3575 282 4649 314"

M=vm/mlx
MIN=27.0   # deployment target, as the guest build sets it

fetch_source() {
    local commit
    commit=$(cat poc/mlx/MLX_COMMIT)
    if [ -d "$M/src/.git" ]; then
        if [ "$(git -C "$M/src" rev-parse HEAD)" != "$commit" ]; then
            echo "$M/src is not at $commit; move it aside and run again" >&2; return 1
        fi
        if git -C "$M/src" apply --reverse --check "$PWD/poc/mlx/mlx-linux.patch" 2>/dev/null; then
            echo "MLX source: $M/src at ${commit:0:10}, patch already applied"; return 0
        fi
        if [ -n "$(git -C "$M/src" status --porcelain)" ]; then
            echo "$M/src has changes that are not mlx-linux.patch; move it aside and run again" >&2; return 1
        fi
    else
        mkdir -p "$M"
        git init -q "$M/src"
        git -C "$M/src" remote add origin https://github.com/ml-explore/mlx
        git -C "$M/src" fetch -q --depth 1 origin "$commit"
        git -C "$M/src" checkout -q FETCH_HEAD
    fi
    git -C "$M/src" apply "$PWD/poc/mlx/mlx-linux.patch"
    echo "MLX source: $M/src at ${commit:0:10} + mlx-linux.patch"
}

build_mac() {
    command -v cmake > /dev/null || { echo "no cmake" >&2; return 1; }
    xcrun -sdk macosx metal --version > /dev/null 2>&1 ||
        { echo "no Metal compiler: xcodebuild -downloadComponent MetalToolchain" >&2; return 1; }
    # The guest builds with MLX_METAL_JIT, so the metallib and the JIT sources must come from a JIT build.
    cmake -S "$M/src" -B "$M/build-mac" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=$MIN \
        -DMLX_BUILD_METAL=ON -DMLX_METAL_JIT=ON -DMLX_BUILD_TESTS=OFF -DMLX_BUILD_EXAMPLES=OFF \
        -DMLX_BUILD_BENCHMARKS=OFF -DMLX_BUILD_PYTHON_BINDINGS=OFF -DBUILD_SHARED_LIBS=OFF > "$M/build-mac.log" 2>&1 ||
        { tail -20 "$M/build-mac.log" >&2; return 1; }
    cmake --build "$M/build-mac" -j "$(sysctl -n hw.ncpu)" >> "$M/build-mac.log" 2>&1 ||
        { tail -20 "$M/build-mac.log" >&2; return 1; }
    local d
    for d in fmt-src json-src gguflib-src; do
        [ -d "$M/build-mac/_deps/$d" ] || { echo "missing $M/build-mac/_deps/$d" >&2; return 1; }
    done
    ls "$M/build-mac/mlx/backend/metal/jit/"*.cpp > /dev/null 2>&1 ||
        { echo "no JIT sources in $M/build-mac/mlx/backend/metal/jit" >&2; return 1; }
    cp "$M/build-mac/mlx/backend/metal/kernels/mlx.metallib" "$M/mlx.metallib"
    echo "MLX for macOS: $M/build-mac ($(du -h "$M/mlx.metallib" | cut -f1) mlx.metallib)"
}

build_native() {
    local p B=$M/build-mac
    mkdir -p "$M/native"
    for p in mlx_check mlx_llm; do
        clang++ -std=c++20 -O2 -mmacosx-version-min=$MIN -I"$M/src" -I"$B" -I"$B/_deps/metal_cpp-src" \
            "poc/mlx/$p.cpp" "$B/libmlx.a" \
            -framework Metal -framework Foundation -framework QuartzCore -framework Accelerate -framework IOKit \
            -o "$M/native/$p-native"
    done
    cp "$M/mlx.metallib" "$M/native/"   # MLX looks for mlx.metallib next to the binary
    mkdir -p "$M/ref"
    (cd "$M/native" && ./mlx_check-native) > "$M/ref/native.txt"
    echo "native reference: $M/ref/native.txt ($(wc -l < "$M/ref/native.txt" | tr -d ' ') lines)"
}

fetch_model() {
    local dir=vm/models/SmolLM2-360M f want got
    mkdir -p "$dir"
    for f in config.json model.safetensors; do
        [ "$f" = config.json ] && want=$MODEL_SHA256_CONFIG || want=$MODEL_SHA256_SAFETENSORS
        if [ ! -f "$dir/$f" ]; then
            curl -fL --progress-bar -o "$dir/$f.part" "https://huggingface.co/$MODEL_REPO/resolve/$MODEL_REV/$f"
            mv "$dir/$f.part" "$dir/$f"
        fi
        got=$(shasum -a 256 "$dir/$f" | cut -d' ' -f1)
        [ "$got" = "$want" ] || { echo "$dir/$f does not match the pinned SHA-256" >&2; return 1; }
    done
    # shellcheck disable=SC2086
    (cd "$M/native" && ./mlx_llm-native "../../models/SmolLM2-360M" $LLM_ARGS) > "$M/ref/llm-native.txt" 2> "$M/ref/llm-native.err"
    echo "model reference: $M/ref/llm-native.txt; native $(grep -o 'decode.*' "$M/ref/llm-native.err" | head -1)"
}

main() {
    local model=0
    case "${1:-}" in
        "") ;;
        --model) model=1 ;;
        *) echo "unknown argument: $1 (only --model)" >&2; return 1 ;;
    esac
    fetch_source
    build_mac
    build_native
    if [ "$model" = 1 ]; then fetch_model; fi
    echo "next, with the VM up:"
    echo "  scripts/ssh.sh 'bash /mnt/spike/poc/mlx/build-guest.sh /mnt/spike/$M/src /mnt/spike/$M/build-mac/_deps /mnt/spike/$M/build-mac/mlx/backend/metal/jit ~/mlx-build'"
}

main "$@"
