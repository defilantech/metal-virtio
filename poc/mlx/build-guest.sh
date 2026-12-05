#!/bin/bash
# Builds MLX in the Linux guest with its Metal backend on this repo's metal-cpp runtime, and the
# check program. Run inside the guest. Inputs come from a Mac build of the same MLX commit
# (poc/mlx/MLX_COMMIT), since three steps need Apple's Metal compiler. poc/mlx/build-mac.sh makes them
# on the Mac and prints the command line for this script:
#   - the MLX source with poc/mlx/mlx-linux.patch applied
#   - deps: the fmt, json and gguflib sources MLX fetches (build-mac/_deps/*-src)
#   - jit: the generated JIT kernel sources (build-mac/mlx/backend/metal/jit)
#   - mlx.metallib, which goes next to the binary at run time (/mnt/work/mlx/run; vm/work/mlx/run on the Mac)
#   build-guest.sh <mlx source> <deps dir> <jit dir> <build dir>
#   build-guest.sh link        relinks the check program against the current runtime (the runtime
#                              is linked in statically, so a runtime or wire change needs this)
set -euo pipefail

MTLCPP=/mnt/spike/poc/mtlcpp     # sources, read-only
LIBCXX=/mnt/work/mtlcpp-libcxx    # the runtime built for libc++ (the guest's output share)
RUN=/mnt/work/mlx/run

link_check() {
    local src=$1 out=$2 here
    here=$(cd "$(dirname "$0")" && pwd)
    # libc++, as MLX is built on macOS (it relies on libc++ behaviour libstdc++ lacks).
    make -s -C "$MTLCPP" OUT=$LIBCXX STDLIB=-stdlib=libc++ $LIBCXX/libmtlcpp.a
    clang++ -std=c++20 -stdlib=libc++ -O2 -fblocks -DMLX_METAL_CPP_27 -I"$MTLCPP/include" -I"$src" -I"$out" -I"$MTLCPP/metal-cpp" \
        "$here/mlx_check.cpp" "$out/libmlx.a" "$LIBCXX/libmtlcpp.a" \
        -lBlocksRuntime -lopenblas -llapacke -llapack -ldl -lpthread -o "$out/mlx_check"
    clang++ -std=c++20 -stdlib=libc++ -O2 -fblocks -DMLX_METAL_CPP_27 -I"$MTLCPP/include" -I"$src" -I"$out" -I"$MTLCPP/metal-cpp" \
        "$here/mlx_llm.cpp" "$out/libmlx.a" "$LIBCXX/libmtlcpp.a" \
        -lBlocksRuntime -lopenblas -llapacke -llapack -ldl -lpthread -o "$out/mlx_llm"
    mkdir -p "$RUN"
    # MLX loads mlx.metallib from next to the binary. build-mac.sh made it; the guest copies it, so the
    # host never writes into vm/work.
    cp /mnt/spike/vm/mlx/mlx.metallib "$RUN/mlx.metallib"
    cp "$out/mlx_check" "$RUN/mlx_check-guest"
    cp "$out/mlx_llm" "$RUN/mlx_llm-guest"
    echo "$src $out" > "$RUN/build-guest.args"
    echo "built $out/mlx_check -> $RUN/mlx_check-guest"
}

main() {
    if [ "${1:-}" = link ]; then
        local args
        args=$(cat "$RUN/build-guest.args")
        link_check $args
        return
    fi
    local src=${1:?mlx source} deps=${2:?deps dir} jit=${3:?jit dir} out=${4:?build dir}
    make -s -C "$MTLCPP" OUT=$LIBCXX STDLIB=-stdlib=libc++ $LIBCXX/libmtlcpp.a
    cmake -S "$src" -B "$out" -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
        -DMLX_METAL_LINUX=ON -DMLX_BUILD_METAL=ON -DMLX_METAL_JIT=ON -DMLX_BUILD_TESTS=OFF -DMLX_BUILD_EXAMPLES=OFF \
        -DMLX_BUILD_BENCHMARKS=OFF -DMLX_BUILD_PYTHON_BINDINGS=OFF -DBUILD_SHARED_LIBS=OFF \
        -DMLX_METAL_VERSION=410 -DMACOS_SDK_VERSION=27.0 -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 \
        -DMETAL_LIB="$LIBCXX/libmtlcpp.a" -DFOUNDATION_LIB=BlocksRuntime -DQUARTZ_LIB=dl \
        -DFETCHCONTENT_SOURCE_DIR_METAL_CPP="$MTLCPP/metal-cpp" -DFETCHCONTENT_SOURCE_DIR_FMT="$deps/fmt-src" \
        -DFETCHCONTENT_SOURCE_DIR_JSON="$deps/json-src" -DFETCHCONTENT_SOURCE_DIR_GGUFLIB="$deps/gguflib-src" \
        -DMLX_JIT_SOURCE_DIR="$jit" -DCMAKE_CXX_FLAGS="-stdlib=libc++ -fblocks -DMLX_METAL_CPP_27 -I$MTLCPP/include" \
        -DCMAKE_EXE_LINKER_FLAGS=-stdlib=libc++ -DCMAKE_SHARED_LINKER_FLAGS=-stdlib=libc++
    cmake --build "$out" -j "$(nproc)"
    link_check "$src" "$out"
}

main "$@"
exit $?
