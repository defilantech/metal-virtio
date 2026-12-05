#!/bin/bash
# Five interleaved rounds on the M5 Max: native llama-bench vs the same bench in a pod on the macnode
# (the real deployment; no second VM). Swap-ins counted per run.
set -u
S=${S:?directory holding model/ and bench-pod.yaml}
O=$(cd "$(dirname "$0")" && pwd)
B=${LLAMA_BENCH:?a native llama-bench built from source at the pinned commit}
M=$S/model/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
K="kubectl --context ${KUBE_CONTEXT:?your cluster context} -n metal-virtio"
sw() { vm_stat | awk '/Swapins/{gsub(/\./,"",$2); print $2}'; }
main() {
  for r in 1 2 3 4 5; do
    a=$(sw); $B -m $M -p 512 -n 128 -d 0,32768 -fa 1 -lzm off -r 3 -o md > $O/native-$r.md 2>/dev/null; b=$(sw)
    echo "round $r native    swapins=+$((b-a)) $(grep -E 'pp512|tg128' $O/native-$r.md | awk -F'|' '{printf "%s=%s ", $(NF-2), $(NF-1)}' | tr -s ' ')"
    a=$(sw)
    sed "s/ROUND/$r/" $S/bench-pod.yaml | $K apply -f - > /dev/null
    for i in $(seq 1 240); do ph=$($K get pod qwen4-bench-$r -o jsonpath='{.status.phase}' 2>/dev/null); case "$ph" in Succeeded|Failed) break;; esac; sleep 5; done
    $K logs qwen4-bench-$r > $O/pod-$r.md 2>&1; b=$(sw)
    echo "round $r pod($ph) swapins=+$((b-a)) $(grep -E 'pp512|tg128' $O/pod-$r.md | awk -F'|' '{printf "%s=%s ", $(NF-2), $(NF-1)}' | tr -s ' ')"
    $K delete pod qwen4-bench-$r --wait=true > /dev/null
  done
  echo "done $(date +%T)"
}
main
