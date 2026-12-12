#!/bin/bash
# Multi-pod GPU compute contention benchmark (Issue #32).
#
# Measures interactive decode tail latency (p50/p95/p99 TTFT and total request latency) on Pod A
# while Pod B runs heavy prefill and sustained compute kernels on the same shared Mac node VM.
# Optionally runs the same two-process baseline natively on macOS to separate Apple silicon Metal
# scheduler contention from virtio-gpu and mvgpu-exec overhead.
#
# Usage:
#   k8s/bench/contention.sh <output-dir>
#
# Environment:
#   CONTAINER       container CLI built from ../../container (default: container)
#   NODE            container machine running the microk8s node (default: macnode)
#   POD_A_URL       OpenAI-compatible endpoint for interactive Pod A
#                   (default: auto-detected from qwen3-8b-mtlv ClusterIP via machine run)
#   POD_B_IMAGE     image with /app/llama-bench for noisy-neighbor Pod B
#                   (default: docker.io/library/llmkube-llama-mtlv:dev)
#   POD_B_MODEL     model path inside Pod B (default: /models/Qwen3-8B-Q4_K_M.gguf)
#   POD_B_PROMPT    llama-bench prefill token length for noisy Pod B (default: 2048)
#   RESOURCE_NAME   extended GPU resource name (default: metal-virtio.dev/gpu-memory-gib)
#   POD_B_UNITS     resource units requested by Pod B (default: 6)
#   SAMPLES         number of interactive requests per phase (default: 20)
#   MAX_TOKENS      completion tokens per interactive request (default: 32)
#   NATIVE_MODEL    optional local GGUF path to also run the native two-process baseline
#   LLAMA_NATIVE    path to native llama.cpp bin dir (default: poc/llama.cpp-native/build/bin)
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
O=${1:?usage: k8s/bench/contention.sh <output-dir>}
mkdir -p "$O"

C=${CONTAINER:-container}
NODE=${NODE:-macnode}
POD_B_IMAGE=${POD_B_IMAGE:-docker.io/library/llmkube-llama-mtlv:dev}
POD_B_MODEL=${POD_B_MODEL:-/models/Qwen3-8B-Q4_K_M.gguf}
POD_B_PROMPT=${POD_B_PROMPT:-2048}
RESOURCE_NAME=${RESOURCE_NAME:-metal-virtio.dev/gpu-memory-gib}
POD_B_UNITS=${POD_B_UNITS:-6}
SAMPLES=${SAMPLES:-20}
MAX_TOKENS=${MAX_TOKENS:-32}
LLAMA_NATIVE=${LLAMA_NATIVE:-$REPO/poc/llama.cpp-native/build/bin}
NATIVE_MODEL=${NATIVE_MODEL:-}

mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }

cleanup() {
    mk -n metal-virtio delete pod gpu-noisy-neighbor --ignore-not-found --wait=false >/dev/null 2>&1 || true
    if [ -n "${NATIVE_SERVER_PID:-}" ]; then
        kill "$NATIVE_SERVER_PID" >/dev/null 2>&1 || true
    fi
    if [ -n "${NATIVE_NOISY_PID:-}" ]; then
        kill "$NATIVE_NOISY_PID" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

measure_endpoint() {
    local label=$1
    local url=$2
    local via_node=$3
    local out_json=$4

    python3 - "$label" "$url" "$via_node" "$C" "$NODE" "$SAMPLES" "$MAX_TOKENS" "$out_json" <<'PY'
import json, math, subprocess, sys, time, urllib.request

label, url, via_node, c_bin, node, samples_s, max_tok_s, out_path = sys.argv[1:]
samples = int(samples_s)
max_tokens = int(max_tok_s)

payload = json.dumps({
    "messages": [{"role": "user", "content": "List four planets in the solar system in one short sentence."}],
    "max_tokens": max_tokens,
    "temperature": 0,
    "stream": True,
    "chat_template_kwargs": {"enable_thinking": False},
}).encode("utf-8")

def pct(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(math.ceil(p * len(s))) - 1))
    return s[idx]

ttft_ms = []
total_ms = []
itl_ms = []
errors = 0

for i in range(samples):
    t0 = time.monotonic()
    first = None
    chunks = 0
    try:
        if via_node == "1":
            # Run curl inside the node VM against ClusterIP to avoid external hop jitter.
            cmd = [
                c_bin, "machine", "run", "-n", node, "--",
                "curl", "-sS", "-N", "-m", "120",
                url, "-H", "Content-Type: application/json",
                "-d", payload.decode("utf-8"),
            ]
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            assert proc.stdout is not None
            for line in proc.stdout:
                if line.startswith("data: ") and "[DONE]" not in line:
                    now = time.monotonic()
                    if first is None:
                        first = now
                    chunks += 1
            rc = proc.wait()
            if rc != 0:
                errors += 1
                continue
        else:
            req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=120) as resp:
                for raw in resp:
                    line = raw.decode("utf-8", errors="ignore")
                    if line.startswith("data: ") and "[DONE]" not in line:
                        now = time.monotonic()
                        if first is None:
                            first = now
                        chunks += 1
        t1 = time.monotonic()
        if first is not None:
            ttft_ms.append((first - t0) * 1000.0)
            total_ms.append((t1 - t0) * 1000.0)
            if chunks > 1:
                itl_ms.append(((t1 - first) * 1000.0) / (chunks - 1))
        else:
            errors += 1
    except Exception:
        errors += 1

summary = {
    "label": label,
    "samples": len(total_ms),
    "errors": errors,
    "ttft_ms": {
        "p50": round(pct(ttft_ms, 0.50), 2),
        "p95": round(pct(ttft_ms, 0.95), 2),
        "p99": round(pct(ttft_ms, 0.99), 2),
        "max": round(max(ttft_ms) if ttft_ms else 0.0, 2),
    },
    "decode_itl_ms": {
        "p50": round(pct(itl_ms, 0.50), 2),
        "p95": round(pct(itl_ms, 0.95), 2),
        "p99": round(pct(itl_ms, 0.99), 2),
        "max": round(max(itl_ms) if itl_ms else 0.0, 2),
    },
    "total_ms": {
        "p50": round(pct(total_ms, 0.50), 2),
        "p95": round(pct(total_ms, 0.95), 2),
        "p99": round(pct(total_ms, 0.99), 2),
        "max": round(max(total_ms) if total_ms else 0.0, 2),
    },
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2)
print(
    f"{label:26s} ok={summary['samples']}/{samples} err={errors} "
    f"ttft_p50={summary['ttft_ms']['p50']:.1f}ms p95={summary['ttft_ms']['p95']:.1f}ms p99={summary['ttft_ms']['p99']:.1f}ms | "
    f"itl_p50={summary['decode_itl_ms']['p50']:.1f}ms p99={summary['decode_itl_ms']['p99']:.1f}ms | "
    f"tot_p50={summary['total_ms']['p50']:.1f}ms p99={summary['total_ms']['p99']:.1f}ms"
)
PY
}

echo "== Phase 1: Pod A interactive decode solo on $NODE"
if [ -n "${POD_A_URL:-}" ]; then
    VIA_NODE=0
    URL_A="$POD_A_URL"
else
    IP_A=$(mk -n metal-virtio get svc qwen3-8b-mtlv -o json | jq -r '.spec.clusterIP')
    URL_A="http://${IP_A}:8080/v1/chat/completions"
    VIA_NODE=1
fi
measure_endpoint "k8s-podA-solo" "$URL_A" "$VIA_NODE" "$O/k8s-solo.json"

echo "== Phase 2: Pod A interactive decode while Pod B runs heavy prefill (-p $POD_B_PROMPT)"
cat > "$O/noisy-pod.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: gpu-noisy-neighbor
  namespace: metal-virtio
spec:
  nodeSelector:
    accelerator: metal-vm
  restartPolicy: Never
  containers:
    - name: noisy
      image: ${POD_B_IMAGE}
      imagePullPolicy: IfNotPresent
      command:
        - /bin/sh
        - -c
        - while true; do /app/llama-bench -m ${POD_B_MODEL} -p ${POD_B_PROMPT} -n 16 -r 1 >/dev/null 2>&1; done
      resources:
        limits:
          ${RESOURCE_NAME}: "${POD_B_UNITS}"
        requests:
          ${RESOURCE_NAME}: "${POD_B_UNITS}"
      volumeMounts:
        - name: models
          mountPath: /models
          readOnly: true
  volumes:
    - name: models
      persistentVolumeClaim:
        claimName: mac-models
YAML

mk apply -f "$O/noisy-pod.yaml" | tail -1
mk -n metal-virtio wait --for=condition=Ready pod/gpu-noisy-neighbor --timeout=120s | tail -1
sleep 5
measure_endpoint "k8s-podA-under-prefillB" "$URL_A" "$VIA_NODE" "$O/k8s-contended.json"
mk -n metal-virtio delete pod gpu-noisy-neighbor --ignore-not-found --wait=false >/dev/null

if [ -n "$NATIVE_MODEL" ] && [ -x "$LLAMA_NATIVE/llama-server" ] && [ -x "$LLAMA_NATIVE/llama-bench" ]; then
    echo "== Phase 3: Native two-process macOS Metal baseline"
    "$LLAMA_NATIVE/llama-server" -m "$NATIVE_MODEL" -ngl 99 --ctx-size 8192 --host 127.0.0.1 --port 18081 >"$O/native-server.log" 2>&1 &
    NATIVE_SERVER_PID=$!
    for _ in $(seq 1 60); do
        curl -sf http://127.0.0.1:18081/health >/dev/null && break
        sleep 1
    done
    measure_endpoint "native-solo" "http://127.0.0.1:18081/v1/chat/completions" 0 "$O/native-solo.json"

    ( while true; do "$LLAMA_NATIVE/llama-bench" -m "$NATIVE_MODEL" -p "$POD_B_PROMPT" -n 16 -r 1 >/dev/null 2>&1; done ) &
    NATIVE_NOISY_PID=$!
    sleep 5
    measure_endpoint "native-2proc-under-prefillB" "http://127.0.0.1:18081/v1/chat/completions" 0 "$O/native-contended.json"
    kill "$NATIVE_NOISY_PID" >/dev/null 2>&1 || true
    NATIVE_NOISY_PID=""
    kill "$NATIVE_SERVER_PID" >/dev/null 2>&1 || true
    NATIVE_SERVER_PID=""
else
    echo "== Phase 3 skipped (set NATIVE_MODEL=/path/to/model.gguf with native llama-server/llama-bench to run native LLM baseline)"
fi

echo "== Done; raw JSON written to $O"
