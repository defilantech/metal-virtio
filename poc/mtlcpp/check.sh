#!/bin/bash
# Runs every metal-cpp check: header build, ABI shape tests, the escape tests, and each conformance
# program natively and in the guest, which must print the same thing. Run on the Mac from the repo
# root with the VM up (scripts/run.sh): the repo is shared read-only at /mnt/spike, and the guest
# builds into /mnt/work/mtlcpp (vm/work/mtlcpp here). Outputs go to vm/check/; the last line says
# PASS or FAIL.
#   poc/mtlcpp/check.sh [repeat]   (repeat: how many times to run each guest program, default 1)
set -uo pipefail

main() {
    local repeat=${1:-1} out=vm/check fail=0
    local G=/mnt/work/mtlcpp  # the guest's build output (read-write share)
    mkdir -p "$out"
    scripts/mount-work.sh || return 1
    rm -f "$out"/*.txt "$out"/*.err
    local tests="compute conformance handlers threads metal4 textures" lib=poc/mtlcpp/prebuilt/lib.metallib
    [ -f "$lib" ] && tests="$tests metallib"  # built on a Mac with Xcode by make-metallib.sh
    [ -f "$lib" ] || echo "metallib: skipped (no $lib; poc/mtlcpp/make-metallib.sh builds it with Xcode's Metal Toolchain)"
    for t in $tests; do
        clang++ -std=c++17 -O2 -Ipoc/mtlcpp/metal-cpp "poc/mtlcpp/tests/$t.cpp" -framework Metal -framework Foundation \
            -o "$out/$t-native" || return 1
        local extra=()
        [ "$t" = metallib ] && extra=("$lib")
        "$out/$t-native" "${extra[@]}" > "$out/$t-native.txt" 2>&1
    done
    scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && make -s OUT=$G clean && make -s OUT=$G all 2>&1 | grep -E 'error|warning' | sort -u | head" > "$out/build.txt" 2>&1
    [ -s "$out/build.txt" ] && { echo "build: $(head -3 "$out/build.txt")"; fail=1; }
    scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && $G/compile_all && echo ok" | grep -q ok && echo "compile_all: ok" || { echo "compile_all: FAILED"; fail=1; }
    local abi
    abi=$(scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && $G/abi_shapes | tail -1")
    echo "abi: $abi"
    [[ "$abi" == *" 0 failed"* ]] || fail=1
    scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && $G/escape" > "$out/escape.txt" 2>/dev/null
    echo "escape: $(tail -1 "$out/escape.txt")"
    [ "$(tail -1 "$out/escape.txt")" = "all refused" ] || fail=1
    # A forged GPU address (Metal 4 argument tables bind any number): another guest program's buffer
    # must be out of reach. Natively the same read sees none of it across two processes and all of
    # it within one (tests/forge.cpp).
    scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && ($G/forge hold 30 > /tmp/forge-hold.txt 2>&1 &); sleep 3;
        ./run-guarded.sh 60 $G/forge read \$(head -1 /tmp/forge-hold.txt)" > "$out/forge.txt" 2>&1
    if grep -q "seen: 0 of 1024" "$out/forge.txt"; then
        echo "forged GPU address: another guest program's buffer out of reach"
    else
        echo "forged GPU address: FAILED ($(head -1 "$out/forge.txt"))"
        fail=1
    fi
    for t in $tests; do
        for i in $(seq 1 "$repeat"); do
            local arg=""
            [ "$t" = metallib ] && arg=/mnt/spike/$lib
            guest_run "$out/$t-guest-$i" "cd /mnt/spike/poc/mtlcpp && ./run-guarded.sh 120 $G/$t $arg"
            if diff -q "$out/$t-native.txt" "$out/$t-guest-$i.txt" >/dev/null; then
                echo "$t run $i: identical to native ($(wc -l < "$out/$t-native.txt" | tr -d ' ') lines)"
            else
                echo "$t run $i: DIFFERS"
                diff "$out/$t-native.txt" "$out/$t-guest-$i.txt" | head -8
                fail=1
            fi
        done
    done
    # Crash isolation (skip with CHECK_CRASH=0, e.g. with MVGPU_EXEC=inprocess, where it would stop
    # the host): a guest program does something fatal to Metal; only its executor should die.
    if [ "${CHECK_CRASH:-1}" = 1 ]; then
        scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && ./run-guarded.sh 60 $G/crash" > "$out/crash.txt" 2>&1
        local host_up=0
        pgrep -x mvgpu-host >/dev/null && host_up=1
        scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && ./run-guarded.sh 120 $G/compute" > "$out/compute-after-crash.txt" 2>&1
        if grep -q "still running" "$out/crash.txt" && [ $host_up = 1 ] && diff -q "$out/compute-native.txt" "$out/compute-after-crash.txt" >/dev/null; then
            echo "crash isolation: the guest program carried on, the host kept running, the next program is identical to native"
        else
            echo "crash isolation: FAILED (host up: $host_up)"
            head -5 "$out/crash.txt"
            fail=1
        fi
    fi

    # MLX, when it has been built (poc/mlx/build-guest.sh) and its native output recorded on the Mac in
    # vm/mlx/ref (native.txt, llm-native.txt). The references stay out of vm/work, which the guest can
    # rewrite to match whatever it prints.
    local mlx=vm/work/mlx/run gmlx=/mnt/work/mlx/run ref=vm/mlx/ref  # host and guest paths; host-only references
    if [ -f "$mlx/native.txt" ] || [ -f "$mlx/llm-native.txt" ]; then
        echo "mlx: native references in $mlx are ignored (the guest can rewrite them); move them to $ref"
    fi
    if [ -x "$mlx/mlx_check-guest" ] && [ -f "$ref/native.txt" ] && [ -f "$mlx/build-guest.args" ]; then
        # The runtime is linked into MLX's binary: relink it against the one just built.
        scripts/ssh.sh "bash /mnt/spike/poc/mlx/build-guest.sh link" > "$out/mlx-link.txt" 2>&1 ||
            { echo "mlx: relink FAILED ($(tail -1 "$out/mlx-link.txt"))"; fail=1; }
        for i in $(seq 1 "$repeat"); do
            guest_run "$out/mlx-guest-$i" "cd $gmlx && /mnt/spike/poc/mtlcpp/run-guarded.sh 120 ./mlx_check-guest"
            if diff -q "$ref/native.txt" "$out/mlx-guest-$i.txt" >/dev/null; then
                echo "mlx run $i: identical to native ($(wc -l < "$ref/native.txt" | tr -d ' ') lines)"
            else
                echo "mlx run $i: DIFFERS"
                diff "$ref/native.txt" "$out/mlx-guest-$i.txt" | head -8
                fail=1
            fi
        done
        # A real model (poc/mlx/mlx_llm.cpp): 32 greedy tokens and the first step's logits, when
        # SmolLM2-360M is in vm/models and its native output is recorded ($ref/llm-native.txt).
        local model=vm/models/SmolLM2-360M
        if [ -x "$mlx/mlx_llm-guest" ] && [ -f "$ref/llm-native.txt" ] && [ -f "$model/model.safetensors" ]; then
            guest_run "$out/llm-guest" "cd $gmlx && /mnt/spike/poc/mtlcpp/run-guarded.sh 120 ./mlx_llm-guest /mnt/spike/$model 32 504 3575 282 4649 314"
            if diff -q "$ref/llm-native.txt" "$out/llm-guest.txt" >/dev/null; then
                echo "model (SmolLM2-360M, 32 greedy tokens): identical to native; $(grep -o 'decode.*' "$out/llm-guest.err")"
            else
                echo "model (SmolLM2-360M): DIFFERS"
                diff "$ref/llm-native.txt" "$out/llm-guest.txt" | head -4
                fail=1
            fi
        fi
    fi
    [ "$fail" = 0 ] && echo PASS || echo FAIL
}

# A guest program hung: what the host executor was doing.
# Runs a guest command (one that uses run-guarded.sh 120) with output to <base>.txt and <base>.err.
# If it is still running after 105 s, samples the host side while the hang is live: run-guarded
# kills the program at 120 s, and its executor exits with it.
guest_run() {
    local base=$1 cmd=$2 waited=0 pid
    scripts/ssh.sh "$cmd" > "$base.txt" 2> "$base.err" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" = 105 ]; then host_sample "$base.host-sample.txt"; fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid"
}

# Samples the VM process and every executor (the Metal work is in the executors).
host_sample() {
    sample "$(pgrep -x mvgpu-host)" 3 -file "$1" >/dev/null 2>&1 || true
    local p
    for p in $(pgrep -x mvgpu-exec); do
        sample "$p" 3 -file "${1%.txt}.exec-$p.txt" >/dev/null 2>&1 || true
    done
}

[ "${1:-}" = --functions-only ] && return 0  # sourced for its helpers (poc/mlx/repeat.sh)
main "$@"
exit $?
