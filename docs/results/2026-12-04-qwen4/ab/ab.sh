#!/bin/bash
# Three interleaved rounds: native llama-bench, then the same bench in a pod on the Mac node.
# Native: llama.cpp at poc/LLAMA_CPP_BASE_COMMIT built from source (poc/setup-llama.sh prints the
# cmake lines), model on the Mac's internal SSD. Pod: bench-pod.yaml (the llmkube-llama-mtlv image,
# the model from the qwen4-models PV of k8s/manifests/33-qwen4-35b-a3b.yaml). Scale the
# InferenceService to 0 first: the device takes one mtlv tenant.
# Usage: LLAMA_BENCH=/path/to/llama-bench MODEL=/path/to/...-00001-of-00002.gguf ./ab.sh
set -u
O=$(cd "$(dirname "$0")" && pwd)
B=${LLAMA_BENCH:?path to a native llama-bench built from source at the pinned commit}
M=${MODEL:?path to Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf}
K="kubectl -n metal-virtio"
main() {
  for r in 1 2 3; do
    echo "== round $r native $(date +%T)"
    "$B" -m "$M" -p 512 -n 128 -d 0,32768 -fa 1 -lzm off -r 3 -o md > "$O/native-$r.md" 2> "$O/native-$r.err"
    grep -E 'pp512|tg128' "$O/native-$r.md"
    echo "== round $r pod $(date +%T)"
    sed "s/ROUND/$r/" "$O/bench-pod.yaml" | $K apply -f - > /dev/null
    for i in $(seq 1 240); do
      ph=$($K get pod "qwen4-bench-$r" -o jsonpath='{.status.phase}' 2>/dev/null)
      case "$ph" in Succeeded|Failed) break ;; esac
      sleep 5
    done
    echo "phase=$ph"
    $K logs "qwen4-bench-$r" > "$O/pod-$r.md" 2>&1
    grep -E 'pp512|tg128' "$O/pod-$r.md"
    $K delete pod "qwen4-bench-$r" --wait=true > /dev/null
  done
}
main
