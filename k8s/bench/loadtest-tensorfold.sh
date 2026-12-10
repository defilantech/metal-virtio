#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck disable=SC2034
C=${CONTAINER:-container}                                   # container CLI built from ../../container
# shellcheck disable=SC2034
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
TF=${TENSORFOLD:-tensorfold}
MODEL=${TF_MODEL:?set TF_MODEL to the MLX model directory}
# Native TensorFold, with the command line the LLMKube metal agent uses
# (qwen38-tf: MLX 4-bit Qwen3.8-27B, --context 65536, --no-thinking), then the same load test.
set -u
S=$1
"$TF" serve "$MODEL" --host 127.0.0.1 --port 18090 --name qwen38-27b-tf --no-update-check --context 65536 --no-thinking > "$S/tf-server.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null; wait $PID 2>/dev/null' EXIT
for i in $(seq 1 300); do curl -sf http://127.0.0.1:18090/v1/models >/dev/null && break; sleep 1; done
echo "ready after ${i}s"
grep -i -E 'parallel|inflight|draft|slot|context|backend' "$S/tf-server.log" | head -8 | cut -c1-200
python3 "$REPO/k8s/bench/loadtest.py" --url http://127.0.0.1:18090/v1 --model qwen38-27b-tf \
  --concurrency 1,2,4,8 --requests-per-level 8 --label native-tensorfold --json "$S/load-27b.jsonl"
