#!/bin/bash
# Is the guest's prefill bimodal, and is it the guest CPU or the host/GPU? Per run: llama-bench pp512
# in a --gpus container, the guest's /proc/stat before and after, and the device's stop line.
set -u
S=${S:?directory holding model/ and bench-pod.yaml}
O=$(cd "$(dirname "$0")" && pwd)
C=${CONTAINER:?the patched container CLI}
K=${KERNEL:?path to vmlinux-arm64-gpu}
Q3=${QWEN3_DIR:?directory holding Qwen3-8B-Q4_K_M.gguf}
run() {  # name dir model extra
  local name=$1 dir=$2 model=$3 extra=$4 i
  for i in $(seq 1 8); do
    local t0; t0=$(date '+%Y-%m-%d %H:%M:%S')
    $C run --rm --gpus all --kernel $K --cpus 8 --memory 28g -v "$dir":/models:ro --entrypoint /bin/sh \
      llmkube-llama-mtlv:qwen4 -c "head -1 /proc/stat; /app/llama-bench -m /models/$model -p 512 -n 0 -fa 1 $extra -r 5 -o md 2>/dev/null | grep pp512; head -1 /proc/stat" \
      > $O/$name-$i.txt 2>&1
    sleep 2
    $C system logs --last 3m 2>/dev/null | grep 'gpu: stop' | tail -1 | sed 's/.*gpu: /gpu: /' >> $O/$name-$i.txt
    python3 - "$O/$name-$i.txt" "$name" "$i" <<'PY'
import sys
lines=open(sys.argv[1]).read().splitlines()
st=[l for l in lines if l.startswith('cpu ')]
pp=[l for l in lines if 'pp512' in l]
gpu=[l for l in lines if l.startswith('gpu:')]
tps=pp[0].split('|')[-2].strip() if pp else '?'
if len(st)==2:
    a=list(map(int,st[0].split()[1:])); b=list(map(int,st[1].split()[1:]))
    d=[y-x for x,y in zip(a,b)]; tot=sum(d); idle=d[3]+d[4]
    busy=f"guest busy {100*(tot-idle)/tot:4.1f}% user {d[0]} sys {d[2]} idle {idle} (ticks)"
else: busy="no /proc/stat"
print(f"{sys.argv[2]} {sys.argv[3]}: pp512 {tps:>18} | {busy} | {gpu[0][:110] if gpu else ''}")
PY
  done
}
main() {
  run qwen4 $S/model Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf "-lzm off"
  run qwen3-8b $Q3 Qwen3-8B-Q4_K_M.gguf ""
  echo "done $(date +%T)"
}
main
