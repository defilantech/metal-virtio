#!/bin/bash
# Runs the MLX check in the guest <n> times (default 30), comparing each run with the native output,
# to reproduce an intermittent hang. On a hang, run-guarded.sh in the guest records each thread's
# wait and backtrace, and the host side is sampled while it is still hung (vm/mlx/repeat/).
# Run on the Mac from the repo root with the VM up and MLX built (build-guest.sh).
#   poc/mlx/repeat.sh [n]
set -uo pipefail
cd "$(dirname "$0")/../.."
source poc/mtlcpp/check.sh --functions-only
n=${1:-30} mlx=vm/mlx/run out=vm/mlx/repeat ok=0 bad=0
mkdir -p "$out"
rm -f "$out"/*
for i in $(seq 1 "$n"); do
    guest_run "$out/run-$i" "cd /mnt/spike/$mlx && /mnt/spike/poc/mtlcpp/run-guarded.sh 120 ./mlx_check-guest"
    if diff -q "$mlx/native.txt" "$out/run-$i.txt" >/dev/null; then
        ok=$((ok + 1))
        rm -f "$out/run-$i.txt" "$out/run-$i.err"
    else
        bad=$((bad + 1))
        echo "run $i: DIFFERS ($(grep -c . "$out/run-$i.txt") lines)"
    fi
done
echo "$ok of $n identical to native, $bad not"
