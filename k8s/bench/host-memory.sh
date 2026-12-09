#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}                                   # container CLI built from ../../container
K=${GPU_KERNEL:?set GPU_KERNEL to a kernel from ../../kernel (gpu.fragment)}
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
set -u
gpu() { ioreg -r -c IOAccelerator -d 1 -w 0 2>/dev/null | grep -o -E '"In use system memory"=[0-9]+' | head -1 | cut -d= -f2; }
wired() { vm_stat | awk '/Pages wired down/{printf "%.2f", $NF*16384/1073741824}'; }
vms() { ps -A -o pid=,comm= | awk '/Virtualization.VirtualMachine/{print $1}' | sort -n; }
helpers() { pgrep -x container-runtime-linux | sort -n; }
g0=$(gpu); w0=$(wired); v0=$(vms); h0=$(helpers)
"$C" run -d --name memtest --gpus all --kernel "$K" --cpus 8 --memory 16g -v "$MD:/models:ro" llmkube-llama-mtlv:test \
  /app/llama-server -m /models/Qwen3.8-27B-Q4_K_M.gguf --host 0.0.0.0 --port 8080 -ngl 99 --ctx-size 8192 --parallel 1 >/dev/null
for _ in $(seq 1 90); do "$C" logs memtest 2>&1 | grep -q 'listening on' && break; sleep 1; done
sleep 3
g1=$(gpu); w1=$(wired)
vnew=$(comm -13 <(echo "$v0") <(vms) | head -1); hnew=$(comm -13 <(echo "$h0") <(helpers) | head -1)
printf "GPU driver 'In use system memory': %.2f GiB -> %.2f GiB (delta %.2f GiB)\n" "$(echo "$g0/1073741824" | bc -l)" "$(echo "$g1/1073741824" | bc -l)" "$(echo "($g1-$g0)/1073741824" | bc -l)"
echo "wired: $w0 GiB -> $w1 GiB"
echo "new VM process $vnew: $(footprint -p $vnew 2>/dev/null | grep -E 'Footprint:' | tr -s ' ' | cut -d: -f2-)  rss=$(ps -o rss= -p $vnew | awk '{printf "%.1f GiB", $1/1048576}')"
echo "new runtime helper $hnew: $(footprint -p $hnew 2>/dev/null | grep -E 'Footprint:' | tr -s ' ' | cut -d: -f2-)  rss=$(ps -o rss= -p $hnew | awk '{printf "%.1f GiB", $1/1048576}')"
footprint -p $hnew 2>/dev/null | grep -E 'IOAccelerator|IOSurface' | sed 's/^/  helper /'
"$C" exec memtest sh -c 'grep -E "MemTotal|MemFree|^Cached" /proc/meminfo' | sed 's/^/  guest /'
"$C" stop memtest >/dev/null 2>&1; "$C" rm -f memtest >/dev/null 2>&1; sleep 3
printf "after stop: GPU in use %.2f GiB, wired %s GiB\n" "$(echo "$(gpu)/1073741824" | bc -l)" "$(wired)"
