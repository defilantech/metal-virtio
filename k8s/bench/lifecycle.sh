#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}                                   # container CLI built from ../../container
K=${GPU_KERNEL:?set GPU_KERNEL to a kernel from ../../kernel (gpu.fragment)}
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }
NODE_IP=$(mk get node "$NODE" -o json | jq -r '[.status.addresses[] | select(.type=="InternalIP")][0].address')
# Lifecycle: 10 short --gpus containers back to back (leaks?), delete the 27B pod, restart the node machine.
set -u
# shellcheck disable=SC2034
S=$1
mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }
memfree() { vm_stat | awk '/Pages free|Pages inactive|Pages speculative/{s+=$NF} END{printf "%.1f", s*16384/1073741824}'; }
helpers() { pgrep -x container-runtime-linux | wc -l | tr -d ' '; }
echo "== 10 sequential --gpus containers (Qwen3-0.6B llama-bench -p 64 -n 16 -r 1)"
echo "before: runtime helpers=$(helpers) free+inactive=$(memfree) GiB"
for i in $(seq 1 10); do
  t0=$(date +%s)
  out=$("$C" run --rm --name cyc$i --gpus all --kernel "$K" --cpus 4 --memory 4g -v "$MD:/models:ro" --entrypoint /app/llama-bench \
    llmkube-llama-mtlv:dev -m /models/Qwen3-0.6B-Q8_0.gguf -p 64 -n 16 -r 1 2>/dev/null | grep -E 'tg16' | awk '{print $(NF-3)}')
  echo "run $i: exit=$? wall=$(( $(date +%s) - t0 ))s tg16=$out"
done
sleep 5
echo "after: runtime helpers=$(helpers) free+inactive=$(memfree) GiB"
echo "host 'gpu: stop' lines for the cycles:"; "$C" system logs --last 10m 2>&1 | grep -E 'uuid=cyc[0-9]+' | grep -E 'gpu: (stop|vm stopping)' | wc -l
echo "== delete the 27B pod"
old=$(mk -n metal-virtio get pods -o json | jq -r '[.items[] | select(.metadata.name | startswith("qwen38-27b"))][0].metadata.name')
mk -n metal-virtio delete pod "$old" --wait=false | tail -1
t0=$(date +%s)
for i in $(seq 1 60); do
  new=$(mk -n metal-virtio get pods -o json | jq -r '[.items[] | select(.metadata.name | startswith("qwen38-27b")) | select(.metadata.deletionTimestamp == null)][0] | "\(.metadata.name) \([.status.containerStatuses[]?.ready] | length > 0 and all)"')
  case "$new" in *" true") break;; esac; sleep 2
done
echo "replacement: $new after $(( $(date +%s) - t0 ))s"
curl -s -m 120 http://$NODE_IP:30827/v1/chat/completions -H 'Content-Type: application/json' -d @"$REPO/k8s/out/chat27.json" | jq -c '{ok: (.choices[0].message.content | length > 0), gen_tps: .timings.predicted_per_second}'
echo "== restart the node machine"
t0=$(date +%s)
"$C" machine stop macnode 2>&1 | tail -1
"$C" machine run -n "$NODE" -- true >/dev/null 2>&1   # run boots a stopped machine
for i in $(seq 1 120); do
  r=$(mk get node "$NODE" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type=="Ready")][0].status // empty')
  [ "$r" = True ] && break; sleep 3
done
echo "node Ready=$r after $(( $(date +%s) - t0 ))s; dri: $("$C" machine run -n "$NODE" -- ls -l /dev/dri/renderD128 2>&1 | tail -1)"
for i in $(seq 1 120); do
  a=$(mk get node "$NODE" -o json 2>/dev/null | jq -r '.status.allocatable["devic.es/metal-gpu"] // empty')
  p=$(mk -n metal-virtio get inferenceservice qwen38-27b-mtlv -o json 2>/dev/null | jq -r .status.phase)
  [ "$a" = 1 ] && [ "$p" = Ready ] && break; sleep 3
done
echo "allocatable metal-gpu=$a 27B phase=$p after $(( $(date +%s) - t0 ))s"
NODE_IP=$(mk get node "$NODE" -o json | jq -r '[.status.addresses[] | select(.type=="InternalIP")][0].address')   # can change across restarts
curl -s -m 180 http://$NODE_IP:30827/v1/chat/completions -H 'Content-Type: application/json' -d @"$REPO/k8s/out/chat27.json" | jq -c '{ok: (.choices[0].message.content | length > 0), gen_tps: .timings.predicted_per_second}'
"$C" system logs --last 10m 2>&1 | grep 'uuid=macnode' | grep -E 'DRIVER_OK|ctx [0-9]+ created' | sed -E 's/^([0-9-]+ [0-9:.]+)[^]]*\] /\1 /' | tail -3
