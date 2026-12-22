#!/bin/bash
# One-command quickstart and hardware report generator for metal-virtio (#22).
#
# Builds apple/container 1.8.0 with container/*.patch (cached under ~/Library/Caches/metal-virtio/try-it),
# downloads and SHA-256 verifies the v0.2.0 GPU guest kernel, starts container services in an isolated
# app-root, runs llama.cpp test-backend-ops on MTL0 (and optional llama-bench if --model is passed),
# and prints a Markdown hardware report matching the "It ran on my Mac" GitHub issue template.
#
# Usage:
#   scripts/try-it.sh [options]
#
# Options:
#   --workdir <dir>        Cache/build directory (default: ~/Library/Caches/metal-virtio/try-it)
#   --container-dir <dir>  Reuse an existing patched apple/container checkout
#   --kernel <path>        Reuse an existing guest kernel image
#   --kernel-name <name>   Release kernel asset name (default: vmlinux-arm64-gpu)
#   --release <tag>        metal-virtio release tag for kernels (default: v0.2.1)
#   --model <path.gguf>    Optional GGUF model to benchmark with llama-bench (-p 512 -n 128 -r 3)
#   --cpus <n>             vCPUs for the test container (default: 4)
#   --memory <size>        RAM for the test container (default: 8g)
#   --full-ops             Run the full test-backend-ops -b MTL0 suite (~21k ops; default: -o ADD)
#   --no-start             Assume patched container services are already running
#   --keep-running         Leave container services running on exit (default: stop if we started them)
#   --report-out <file>    Write the Markdown hardware report to <file> as well as stdout
#   -h, --help             Show this help
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONTAINER_TAG="${CONTAINER_TAG:-1.8.0}"
RELEASE_TAG="v0.2.1"
KERNEL_NAME="vmlinux-arm64-gpu"
WORKDIR="${HOME}/Library/Caches/metal-virtio/try-it"
CONTAINER_DIR=""
KERNEL_PATH=""
MODEL_PATH=""
CPUS=4
MEMORY="8g"
FULL_OPS=0
NO_START=0
KEEP_RUNNING=0
REPORT_OUT=""

usage() {
  sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --workdir)       WORKDIR=$2; shift 2 ;;
    --container-dir) CONTAINER_DIR=$2; shift 2 ;;
    --kernel)        KERNEL_PATH=$2; shift 2 ;;
    --kernel-name)   KERNEL_NAME=$2; shift 2 ;;
    --release)       RELEASE_TAG=$2; shift 2 ;;
    --model)         MODEL_PATH=$2; shift 2 ;;
    --cpus)          CPUS=$2; shift 2 ;;
    --memory)        MEMORY=$2; shift 2 ;;
    --full-ops)      FULL_OPS=1; shift ;;
    --no-start)      NO_START=1; shift ;;
    --keep-running)  KEEP_RUNNING=1; shift ;;
    --report-out)    REPORT_OUT=$2; shift 2 ;;
    -h|--help)       usage; exit 0 ;;
    *)               echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log() { printf '\n==> %s\n' "$*"; }

# ---- Preflight ---------------------------------------------------------------
if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "error: metal-virtio requires an Apple silicon Mac (arm64 macOS)" >&2
  exit 1
fi

MACOS_VER=$(sw_vers -productVersion)
MACOS_BUILD=$(sw_vers -buildVersion)
MACOS_MAJOR=${MACOS_VER%%.*}
if [ "${MACOS_MAJOR:-0}" -lt 27 ]; then
  echo "error: macOS 27 or later is required for VZCustomVirtioDevice (found ${MACOS_VER} ${MACOS_BUILD})" >&2
  exit 1
fi

HW_MODEL=$(sysctl -n hw.model 2>/dev/null || echo "Mac")
CHIP=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "Apple Silicon")
MEM_BYTES=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
MEM_GB=$(( MEM_BYTES / 1024 / 1024 / 1024 ))
REPO_REV=$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown")
LLAMA_TAG=$(cut -c1-7 "$REPO_ROOT/poc/LLAMA_CPP_BASE_COMMIT")
TEST_IMAGE="ghcr.io/defilantech/llmkube-llama-mtlv:${LLAMA_TAG}-test"

log "Host: ${HW_MODEL}, ${CHIP}, ${MEM_GB} GB | macOS ${MACOS_VER} (${MACOS_BUILD}) | metal-virtio ${REPO_REV}"

mkdir -p "$WORKDIR"
if [ -z "$CONTAINER_DIR" ]; then
  CONTAINER_DIR="${WORKDIR}/container-${CONTAINER_TAG}"
fi
APP_ROOT="${WORKDIR}/app-root"

# ---- Step 1: Patched apple/container ----------------------------------------
if [ -x "${CONTAINER_DIR}/bin/container" ] && \
   [ -x "${CONTAINER_DIR}/libexec/container/plugins/container-runtime-linux/bin/mvgpu-exec" ]; then
  log "Reusing patched apple/container at ${CONTAINER_DIR}"
else
  case "$CONTAINER_DIR" in
    "${HOME}/Documents"*|"${HOME}/Desktop"*)
      echo "warning: building under ~/Documents or ~/Desktop may cause apple/container network creation to fail" >&2
      ;;
  esac
  if ! command -v swift >/dev/null 2>&1; then
    echo "error: Swift/Xcode toolchain not found (install Xcode 26.4+ or Command Line Tools)" >&2
    exit 1
  fi
  if [ ! -d "${CONTAINER_DIR}/.git" ]; then
    log "Cloning apple/container ${CONTAINER_TAG} into ${CONTAINER_DIR}"
    git clone --depth 1 --branch "$CONTAINER_TAG" https://github.com/apple/container.git "$CONTAINER_DIR"
    log "Applying metal-virtio patches"
    git -C "$CONTAINER_DIR" -c user.name="metal-virtio" -c user.email="metal-virtio@local" \
      am "$REPO_ROOT"/container/*.patch
  fi
  log "Building patched apple/container (release, no sudo)"
  make -C "$CONTAINER_DIR" BUILD_CONFIGURATION=release build
  make -C "$CONTAINER_DIR" BUILD_CONFIGURATION=release DEST_DIR="${CONTAINER_DIR}/" SUDO= ALLOW_MISSING_CLUSTER_SHIM=true install
fi

CONTAINER_DIR=$(cd "$CONTAINER_DIR" && pwd -P)
CONTAINER_BIN="${CONTAINER_DIR}/bin/container"
CONTAINER_VER=$("$CONTAINER_BIN" --version 2>/dev/null || echo "unknown")
log "Using ${CONTAINER_VER}"

# ---- Step 2: Guest kernel ---------------------------------------------------
if [ -z "$KERNEL_PATH" ]; then
  KERNEL_DIR="${WORKDIR}/kernels-${RELEASE_TAG}"
  mkdir -p "$KERNEL_DIR"
  KERNEL_PATH="${KERNEL_DIR}/${KERNEL_NAME}"
  SUMS_PATH="${KERNEL_DIR}/SHA256SUMS"
  BASE_URL="https://github.com/defilantech/metal-virtio/releases/download/${RELEASE_TAG}"
  if [ ! -f "$SUMS_PATH" ]; then
    log "Downloading ${RELEASE_TAG} SHA256SUMS"
    curl -fsSLo "$SUMS_PATH" "${BASE_URL}/SHA256SUMS"
  fi
  if [ ! -f "$KERNEL_PATH" ]; then
    log "Downloading ${KERNEL_NAME} (${RELEASE_TAG})"
    curl -fsSLo "$KERNEL_PATH" "${BASE_URL}/${KERNEL_NAME}"
  fi
  log "Verifying ${KERNEL_NAME} SHA-256"
  (cd "$KERNEL_DIR" && grep " ${KERNEL_NAME}\$" SHA256SUMS | shasum -a 256 -c -)
else
  KERNEL_PATH=$(cd "$(dirname "$KERNEL_PATH")" && pwd -P)/$(basename "$KERNEL_PATH")
  log "Using guest kernel ${KERNEL_PATH}"
fi

# ---- Step 3: Start container services ---------------------------------------
STARTED_SERVICES=0
cleanup() {
  if [ "$STARTED_SERVICES" -eq 1 ] && [ "$KEEP_RUNNING" -eq 0 ]; then
    log "Stopping test container services"
    "$CONTAINER_BIN" system stop >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [ "$NO_START" -eq 0 ]; then
  EXISTING_PID=$(pgrep -x container-apiserver || true)
  if [ -n "$EXISTING_PID" ]; then
    EXISTING_CMD=$(ps -p "$EXISTING_PID" -o args= 2>/dev/null || true)
    case "$EXISTING_CMD" in
      "${CONTAINER_DIR}/bin/container-apiserver"*)
        log "Patched container-apiserver is already running (pid ${EXISTING_PID})"
        ;;
      *)
        echo "error: another container-apiserver is running: ${EXISTING_CMD}" >&2
        echo "Stop it first with 'container system stop' (or 'launchctl remove com.apple.container.apiserver'), then re-run." >&2
        exit 1
        ;;
    esac
  else
    log "Starting patched container services (isolated app-root: ${APP_ROOT})"
    "$CONTAINER_BIN" system start --install-root "$CONTAINER_DIR" --app-root "$APP_ROOT" --enable-kernel-install
    STARTED_SERVICES=1
  fi
fi

# ---- Step 4: GPU verification -----------------------------------------------
OPS_ARGS=(-b MTL0)
OPS_DESC="full test-backend-ops -b MTL0"
if [ "$FULL_OPS" -eq 0 ]; then
  OPS_ARGS+=(-o ADD)
  OPS_DESC="test-backend-ops -b MTL0 -o ADD (smoke; pass --full-ops for all ~21k ops)"
fi

log "Running ${OPS_DESC} in a --gpus all container"
OPS_LOG=$(mktemp)
OPS_RC=0
if "$CONTAINER_BIN" run --rm --gpus all --kernel "$KERNEL_PATH" --cpus "$CPUS" --memory "$MEMORY" \
    --entrypoint /app/test-backend-ops "$TEST_IMAGE" "${OPS_ARGS[@]}" 2>&1 | tee "$OPS_LOG"; then
  OPS_RC=0
else
  OPS_RC=$?
fi

GPU_LINE=$(grep -m1 'GPU name:' "$OPS_LOG" | tr -d '\r' || true)
FAMILY_LINES=$(grep 'GPU family:' "$OPS_LOG" | tr -d '\r' | paste -sd ';' - | sed 's/;/; /g' || true)
SUMMARY_LINE=$(grep -E '[0-9]+/[0-9]+ tests passed|Backend MTL0:' "$OPS_LOG" | tail -n 2 | tr -d '\r' | sed 's/^ *//' | paste -sd ';' - | sed 's/;/; /g' || true)

SMI_JSON=$("$CONTAINER_BIN" run --rm --gpus all --kernel "$KERNEL_PATH" --cpus "$CPUS" --memory "$MEMORY" \
  --entrypoint /bin/sh "$TEST_IMAGE" -c 'if [ -x /app/metal-smi ]; then /app/metal-smi --json; fi' 2>/dev/null | tr -d '\r' || true)

BENCH_OUT=""
BENCH_RC=0
if [ -n "$MODEL_PATH" ]; then
  if [ ! -f "$MODEL_PATH" ]; then
    echo "error: --model not found: ${MODEL_PATH}" >&2
    exit 1
  fi
  MODEL_DIR=$(cd "$(dirname "$MODEL_PATH")" && pwd -P)
  MODEL_BASE=$(basename "$MODEL_PATH")
  log "Running llama-bench on ${MODEL_BASE} (-p 512 -n 128 -r 3)"
  BENCH_LOG=$(mktemp)
  if "$CONTAINER_BIN" run --rm --gpus all --kernel "$KERNEL_PATH" --cpus "$CPUS" --memory "$MEMORY" \
      -v "${MODEL_DIR}:/models:ro" --entrypoint /app/llama-bench "$TEST_IMAGE" \
      -m "/models/${MODEL_BASE}" -p 512 -n 128 -r 3 2>&1 | tee "$BENCH_LOG"; then
    BENCH_RC=0
  else
    BENCH_RC=$?
  fi
  BENCH_OUT=$(grep -E '^\|' "$BENCH_LOG" || tail -n 10 "$BENCH_LOG")
  rm -f "$BENCH_LOG"
fi

GPU_LOGS=$("$CONTAINER_BIN" system logs --last 5m 2>/dev/null | grep 'gpu:' | tail -n 10 || true)

RESULT_WORD="Yes"
if [ "$OPS_RC" -ne 0 ] || [ "$BENCH_RC" -ne 0 ]; then
  RESULT_WORD="No"
fi

REPORT=$(cat <<EOF
### Mac
${HW_MODEL}, ${CHIP}, ${MEM_GB} GB

### macOS version and build
${MACOS_VER} (${MACOS_BUILD})

### What you ran
- The quickstart (container run --gpus) via scripts/try-it.sh (${OPS_DESC})

### Did it work?
${RESULT_WORD}

### Versions
${REPO_REV}, ${CONTAINER_VER}, $(basename "$KERNEL_PATH") (${RELEASE_TAG})

### Numbers
\`\`\`text
${GPU_LINE:-GPU line not captured}
${FAMILY_LINES:-GPU family lines not captured}
${SUMMARY_LINE:-test summary not captured}
${BENCH_OUT:+
$BENCH_OUT}
\`\`\`
${SMI_JSON:+
<details>
<summary>metal-smi --json</summary>

\`\`\`json
${SMI_JSON}
\`\`\`
</details>}

### What happened
- \`test-backend-ops\` exit code: ${OPS_RC}
$( [ -n "$MODEL_PATH" ] && echo "- \`llama-bench\` exit code: ${BENCH_RC}" )
- Recent host \`gpu:\` logs:
\`\`\`text
${GPU_LOGS:-(no gpu: log lines captured)}
\`\`\`
EOF
)

log "Hardware report (paste into https://github.com/defilantech/metal-virtio/issues/new?template=01-ran-on-my-mac.yml)"
printf '%s\n' "$REPORT"

if [ -n "$REPORT_OUT" ]; then
  printf '%s\n' "$REPORT" > "$REPORT_OUT"
  log "Saved report to ${REPORT_OUT}"
fi

rm -f "$OPS_LOG"
[ "$OPS_RC" -eq 0 ] && [ "$BENCH_RC" -eq 0 ]
