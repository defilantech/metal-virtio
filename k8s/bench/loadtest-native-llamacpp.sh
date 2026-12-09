#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck disable=SC2034
C=${CONTAINER:-container}                                   # container CLI built from ../../container
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
BIN=$REPO/poc/llama.cpp-native/build/bin/llama-server
M=$MD/Qwen3.8-27B-Q4_K_M.gguf
# Native llama-server with the flags LLMKube passed the pod, then the same load test.
set -u
S=$1
"$BIN" --model "$M" --port 18080 --host 127.0.0.1 --alias qwen38-27b-native --n-gpu-layers 99 --ctx-size 8192 --metrics > "$S/native-server.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null; wait $PID 2>/dev/null' EXIT
for _ in $(seq 1 120); do curl -sf http://127.0.0.1:18080/health >/dev/null && break; sleep 1; done
grep -E 'n_slots|kv_unified' "$S/native-server.log" | head -2
python3 "$REPO/k8s/bench/loadtest.py" --url http://127.0.0.1:18080/v1 --model qwen38-27b-native \
  --concurrency 1,2,4,8 --requests-per-level 8 --no-thinking --label native-llamacpp --json "$S/load-27b.jsonl"
