#!/bin/bash
# Builds and installs Python mlx (with its Metal backend on metal-cpp / virtio-gpu) in a Linux
# arm64 guest VM or container.
#
# Usage:
#   build-python-guest.sh <mlx source> <deps dir> <jit dir> <metallib dir> [venv dir]
#
# Required inputs (produced on macOS by poc/mlx/build-mac.sh):
#   mlx source    MLX source tree with poc/mlx/mlx-linux.patch applied
#   deps dir      build-mac/_deps (fmt-src, json-src, gguflib-src)
#   jit dir       build-mac/mlx/backend/metal/jit
#   metallib dir  directory containing mlx.metallib
#   venv dir      target Python virtualenv (default: ~/mlx-venv)
#
# Environment overrides:
#   MTLCPP        path to poc/mtlcpp (default: /mnt/spike/poc/mtlcpp)
#   LIBCXX_OUT    build dir for libc++ libmtlcpp.a (default: /mnt/work/mtlcpp-libcxx)
#   INSTALL_MLX_LM  set to 1 to also pip-install mlx-lm into the venv (default: 0)
set -euo pipefail

SRC=${1:?usage: build-python-guest.sh <mlx source> <deps dir> <jit dir> <metallib dir> [venv dir]}
DEPS=${2:?missing deps dir}
JIT=${3:?missing jit dir}
METALLIB_DIR=${4:?missing metallib dir}
VENV=${5:-$HOME/mlx-venv}

MTLCPP=${MTLCPP:-/mnt/spike/poc/mtlcpp}
LIBCXX_OUT=${LIBCXX_OUT:-/mnt/work/mtlcpp-libcxx}

[ -f "$METALLIB_DIR/mlx.metallib" ] || { echo "missing $METALLIB_DIR/mlx.metallib" >&2; exit 1; }
[ -d "$MTLCPP/metal-cpp" ] || { echo "missing $MTLCPP/metal-cpp (run poc/mtlcpp/setup.sh on host)" >&2; exit 1; }

# Build PIC libc++ libmtlcpp.a for linking into libmlx.so.
make -s -C "$MTLCPP" OUT="$LIBCXX_OUT" STDLIB=-stdlib=libc++ "$LIBCXX_OUT/libmtlcpp.a"

if [ ! -x "$VENV/bin/python" ]; then
    python3 -m venv "$VENV"
fi

"$VENV/bin/pip" install --upgrade pip setuptools wheel

# Setuptools' setup.py splits CMAKE_ARGS on spaces, so multi-flag values go in CXXFLAGS / LDFLAGS.
export CC=clang
export CXX=clang++
export DEV_RELEASE=1
export CXXFLAGS="-stdlib=libc++ -fblocks -DMLX_METAL_CPP_27 -I${MTLCPP}/include"
export LDFLAGS="-stdlib=libc++ -fuse-ld=lld"

LLVM_AR=$(command -v llvm-ar)
LLVM_RANLIB=$(command -v llvm-ranlib)

CMAKE_ARGS_LIST=(
    "-DCMAKE_C_COMPILER=clang"
    "-DCMAKE_CXX_COMPILER=clang++"
    "-DCMAKE_AR=${LLVM_AR}"
    "-DCMAKE_RANLIB=${LLVM_RANLIB}"
    "-DCMAKE_INSTALL_LIBDIR=lib"
    "-DMLX_METAL_LINUX=ON"
    "-DMLX_BUILD_METAL=ON"
    "-DMLX_METAL_JIT=ON"
    "-DMLX_METAL_VERSION=410"
    "-DMACOS_SDK_VERSION=27.0"
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=27.0"
    "-DMLX_BUILD_PYTHON_STUBS=OFF"
    "-DMETAL_LIB=${LIBCXX_OUT}/libmtlcpp.a"
    "-DFOUNDATION_LIB=BlocksRuntime"
    "-DQUARTZ_LIB=dl"
    "-DFETCHCONTENT_SOURCE_DIR_METAL_CPP=${MTLCPP}/metal-cpp"
    "-DFETCHCONTENT_SOURCE_DIR_FMT=${DEPS}/fmt-src"
    "-DFETCHCONTENT_SOURCE_DIR_JSON=${DEPS}/json-src"
    "-DFETCHCONTENT_SOURCE_DIR_GGUFLIB=${DEPS}/gguflib-src"
    "-DMLX_JIT_SOURCE_DIR=${JIT}"
    "-DMLX_METAL_PATH=${METALLIB_DIR}"
)
if [ -d "${DEPS}/nanobind-src" ]; then
    CMAKE_ARGS_LIST+=("-DFETCHCONTENT_SOURCE_DIR_NANOBIND=${DEPS}/nanobind-src")
fi
export CMAKE_ARGS="${CMAKE_ARGS_LIST[*]}"
export CMAKE_BUILD_PARALLEL_LEVEL=${CMAKE_BUILD_PARALLEL_LEVEL:-$(nproc)}

# Copy source to a writable build dir if the source tree is on a read-only share.
BUILD_SRC="$SRC"
TMP_SRC=""
if [ ! -w "$SRC" ]; then
    TMP_SRC=$(mktemp -d)
    trap 'rm -rf "$TMP_SRC"' EXIT
    cp -a "$SRC/." "$TMP_SRC/"
    BUILD_SRC="$TMP_SRC"
fi

"$VENV/bin/pip" install --no-build-isolation --no-deps --force-reinstall "$BUILD_SRC"

SITE_MLX=$("$VENV/bin/python" -c "import pathlib, sysconfig; print(pathlib.Path(sysconfig.get_paths()['purelib']) / 'mlx')")
[ -f "$SITE_MLX/lib/mlx.metallib" ] || { echo "missing installed $SITE_MLX/lib/mlx.metallib" >&2; exit 1; }
[ -f "$SITE_MLX/lib/libmlx.so" ] || { echo "missing installed $SITE_MLX/lib/libmlx.so" >&2; exit 1; }
echo "installed Metal-enabled mlx into $SITE_MLX"

if [ -e "${MTLV_RENDER_NODE:-/dev/dri/renderD128}" ]; then
    "$VENV/bin/python" -c "import mlx.core as mx; assert mx.metal.is_available(), 'Metal backend not enabled'; print('mlx', mx.__version__, 'device:', mx.default_device())"
fi

if [ "${INSTALL_MLX_LM:-0}" = "1" ]; then
    "$VENV/bin/pip" install --no-cache-dir mlx-lm
    # Verify mlx-lm did not replace the Metal-enabled mlx package with CPU-only mlx.
    [ -f "$SITE_MLX/lib/mlx.metallib" ] || { echo "mlx overwritten with CPU build" >&2; exit 1; }
    if [ -e "${MTLV_RENDER_NODE:-/dev/dri/renderD128}" ]; then
        "$VENV/bin/python" -c "import mlx.core as mx, mlx_lm; assert mx.metal.is_available(); print('mlx-lm ready on', mx.default_device())"
    fi
fi
