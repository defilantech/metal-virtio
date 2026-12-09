#!/bin/bash
# Boot once per shared-region size and record whether firmware + driver come up.
# Usage: scripts/shm-sizes.sh <mem-gb> <size-gb>...
set -uo pipefail
cd "$(dirname "$0")/.." || exit
MEM=$1; shift
for SZ in "$@"; do
  pkill -TERM -f "mvgpu-host run" 2>/dev/null
  for _ in $(seq 1 25); do pgrep -f "mvgpu-host run" >/dev/null || break; sleep 1; done
  LOG=vm/shm-$MEM-$SZ.log
  (scripts/run.sh --shm-gb "$SZ" --mem-gb "$MEM" --cpus 4 > "$LOG" 2>&1 &)
  RESULT="timeout"
  for _ in $(seq 1 30); do
    sleep 1
    if grep -q "DRIVER_OK" "$LOG"; then RESULT="boots, driver OK"; break; fi
    if grep -q "guest stopped\|start failed\|error" "$LOG"; then RESULT="firmware stop / error"; break; fi
  done
  WIN=""
  if [ "$RESULT" = "boots, driver OK" ]; then
    for _ in $(seq 1 40); do scripts/ssh.sh true 2>/dev/null && break; sleep 1; done
    WIN=$(scripts/ssh.sh "sudo dmesg | grep -o 'Host memory window: .*'" 2>/dev/null)
  fi
  echo "mem=${MEM}G shm=${SZ}G: $RESULT ${WIN}"
done
pkill -TERM -f "mvgpu-host run" 2>/dev/null
for _ in $(seq 1 25); do pgrep -f "mvgpu-host run" >/dev/null || break; sleep 1; done
