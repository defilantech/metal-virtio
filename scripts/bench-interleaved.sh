#!/bin/bash
# Native vs VM llama-bench, three interleaved rounds per model, after a warm-up of each.
# Run from the repo root on the host with the VM up (scripts/run.sh --shm-gb 8 ...). Models in poc/models.
set -uo pipefail
cd "$(dirname "$0")/.." || exit
OUT=${OUT:-vm/bench}
mkdir -p "$OUT"
MODELS=${MODELS:-"Qwen3-8B-Q4_K_M google_gemma-3-12b-it-Q5_K_M"}
ROUNDS=${ROUNDS:-3}
NATIVE=poc/llama.cpp-native/build/bin/llama-bench
# shellcheck disable=SC2088
GUEST='~/llama-build/bin/llama-bench'

{ date; sysctl -n vm.loadavg; memory_pressure | tail -1; } > "$OUT/conditions-start.txt"

for m in $MODELS; do
  "$NATIVE" -m "poc/models/$m.gguf" -p 64 -n 16 -r 1 > "$OUT/$m-native-warmup.log" 2>&1
  scripts/ssh.sh "$GUEST -m /mnt/spike/poc/models/$m.gguf -p 64 -n 16 -r 1" > "$OUT/$m-vm-warmup.log" 2>&1
  for r in $(seq 1 "$ROUNDS"); do
    "$NATIVE" -m "poc/models/$m.gguf" -p 512 -n 128 -r 3 -o md > "$OUT/$m-native-r$r.md" 2> "$OUT/$m-native-r$r.log"
    scripts/ssh.sh "$GUEST -m /mnt/spike/poc/models/$m.gguf -p 512 -n 128 -r 3 -o md" \
      > "$OUT/$m-vm-r$r.md" 2> "$OUT/$m-vm-r$r.log"
    echo "$m round $r done"
  done
done

{ date; sysctl -n vm.loadavg; memory_pressure | tail -1; } > "$OUT/conditions-end.txt"
echo "bench done"
