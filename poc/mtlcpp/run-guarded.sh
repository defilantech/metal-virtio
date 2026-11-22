#!/bin/bash
# Runs a guest program with a time limit. If it is still running at the limit, prints where each of
# its threads is waiting (wait channel and kernel stack, and each thread's backtrace when gdb is
# installed) to stderr before killing it, so a hang leaves evidence. Exit status: the program's, or
# 124 on a timeout.
#   run-guarded.sh <seconds> <program> [args...]
set -uo pipefail

main() {
    local limit=${1:?seconds} pid waited=0
    shift
    "$@" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$((limit * 10))" ]; then
            echo "run-guarded: $1 still running after ${limit}s; threads:" >&2
            for t in /proc/"$pid"/task/*; do
                echo "  $(basename "$t") $(cat "$t/comm") wchan=$(cat "$t/wchan")" >&2
                sudo cat "$t/stack" 2>/dev/null | sed 's/^/    /' >&2
            done
            if command -v gdb >/dev/null; then
                echo "run-guarded: backtraces:" >&2
                sudo gdb -p "$pid" -batch -nx -ex "set pagination off" -ex "thread apply all bt 25" 2>&1 |
                    grep -E "^(Thread|#)" | sed 's/^/  /' >&2
            fi
            kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 0.1
        waited=$((waited + 1))
    done
    wait "$pid"
}

main "$@"
exit $?
