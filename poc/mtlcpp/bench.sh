#!/bin/bash
# Runs the metal-cpp performance program natively and in the guest, and the same workloads through
# mtlv in the guest, N times each. Run on the Mac from the repo root with the VM up (scripts/run.sh:
# the repo read-only at /mnt/spike, the guest's build output in /mnt/work); results go to
# vm/bench/<label>/.
#   poc/mtlcpp/bench.sh <label> [runs]
set -euo pipefail

main() {
    local label=${1:?label} runs=${2:-3}
    local out=vm/bench/$label
    mkdir -p "$out"
    clang++ -std=c++17 -O2 -Ipoc/mtlcpp/metal-cpp poc/mtlcpp/tests/bench.cpp -framework Metal -framework Foundation -o vm/bench-native
    local G=/mnt/work/mtlcpp
    scripts/mount-work.sh
    scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && make -s OUT=$G $G/bench $G/bench_mtlv"
    for i in $(seq 1 "$runs"); do
        vm/bench-native > "$out/native-$i.txt" 2>&1
        scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && $G/bench" > "$out/mtlcpp-$i.txt" 2>&1
        scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && $G/bench_mtlv" > "$out/mtlv-$i.txt" 2>&1
    done
    # Message and round-trip counts, in a separate untimed run (the counters cost time per message).
    scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && MTLCPP_STATS=1 $G/bench" > "$out/mtlcpp-stats.txt" 2>&1
    for f in native mtlcpp mtlv; do
        echo "== $f"
        cat "$out/$f-"[0-9]*.txt | grep -E "^(sync|empty|one|dispatch|token|bandwidth)" | sort
    done
}

main "$@"
exit $?
