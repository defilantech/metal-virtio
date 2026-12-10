#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}                                   # container CLI built from ../../container
K=${GPU_KERNEL:?set GPU_KERNEL to a kernel from ../../kernel (gpu.fragment)}
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
NATIVE=$REPO/poc/llama.cpp-native/build/bin/llama-bench
# Interleaved llama-bench on a quiet machine: native, spike VM, --gpus container, LLMKube pod.
set -u
OUT=$1
ARGS="-p 512 -n 128 -r 5"
mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }
: > "$OUT"
for round in 1 2 3; do
  for m in Qwen3.8-27B-Q4_K_M Qwen3-8B-Q4_K_M Qwen3-0.6B-Q8_0; do
    for mode in native vm container pod; do
      echo "round=$round model=$m mode=$mode start=$(date -u +%T)" >> "$OUT"
      case $mode in
        native) "$NATIVE" -m "$MD/$m.gguf" $ARGS 2>/dev/null ;;
        vm) (cd "$REPO" && scripts/ssh.sh "\$HOME/llama-build/bin/llama-bench -m /mnt/spike/poc/models/$m.gguf $ARGS 2>/dev/null") ;;
        container) "$C" run --rm --name qbench --gpus all --kernel "$K" --cpus 8 --memory 16g -v "$MD:/models:ro" --entrypoint /app/llama-bench llmkube-llama-mtlv:dev -m "/models/$m.gguf" $ARGS 2>/dev/null ;;
        pod) mk -n metal-virtio exec deploy/qwen38-27b-mtlv -c llama-server -- /app/llama-bench -m "/model-source/$m.gguf" $ARGS 2>/dev/null ;;
      esac | grep -E '^\| [a-z]' | grep -v '^| model' >> "$OUT"
    done
  done
done
echo "done $(date -u +%T)" >> "$OUT"
