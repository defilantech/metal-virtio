#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}                                   # container CLI built from ../../container
K=${GPU_KERNEL:?set GPU_KERNEL to a kernel from ../../kernel (gpu.fragment)}
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
set -u
S=$1; O=$2
for ctx in 65536 98304; do
  name=lc$ctx; log=$S/limit4-$ctx.log
  "$C" rm -f $name >/dev/null 2>&1
  "$C" run -d --name $name --gpus all --kernel "$K" --cpus 8 --memory 16g -v "$MD:/models:ro" -v "$O:/req:ro" \
    llmkube-llama-mtlv:test /app/llama-server -m /models/Qwen3.8-27B-Q4_K_M.gguf --host 0.0.0.0 --port 8080 -ngl 99 --ctx-size $ctx --parallel 1 >/dev/null
  for _ in $(seq 1 90); do "$C" logs $name > "$log" 2>&1; grep -q 'listening on' "$log" && break; sleep 1; done
  short=$("$C" exec $name curl -s -m 60 http://127.0.0.1:8080/v1/chat/completions -H Content-Type:application/json -d @/req/short-req.json | jq -r '.choices[0].message.content' | tr '\n' ' ')
  long=$("$C" exec $name curl -s -m 600 http://127.0.0.1:8080/v1/chat/completions -H Content-Type:application/json -d @/req/long-req.json | jq -c '{prompt_tokens: .usage.prompt_tokens, prompt_tps: (.timings.prompt_per_second|floor), gen_tps: (.timings.predicted_per_second*10|floor/10), reply: (.choices[0].message.content[0:80])}')
  echo "ctx=$ctx short=[$short] long=$long"
  if [ $ctx = 65536 ]; then
    hp=$(pgrep -x container-runtime-linux | tail -1)
    vp=$(ps -A -o pid=,comm= | awk '/Virtualization.VirtualMachine/{print $1}' | tail -1)
    echo "-- memory (27B loaded, ctx 65536, after a 16k-token prompt); helper pid $hp, VM pid $vp:"
    footprint -p $hp 2>/dev/null | grep -E 'Footprint:|IOAccelerator|IOSurface|MALLOC|VM_ALLOCATE|Dirty' | head -6 | sed 's/^/  helper: /'
    footprint -p $vp 2>/dev/null | grep -E 'Footprint:|IOAccelerator|IOSurface|VM_ALLOCATE|Mach|shared' | head -6 | sed 's/^/  vm: /'
    "$C" exec $name sh -c 'grep -E "MemTotal|MemFree|^Cached" /proc/meminfo' | sed 's/^/  guest: /'
  fi
  "$C" stop $name >/dev/null 2>&1; "$C" rm -f $name >/dev/null 2>&1; sleep 2
done
