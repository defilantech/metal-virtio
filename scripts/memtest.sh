#!/bin/bash
# Guest memory integrity under host memory pressure (see docs/poc-results.md).
# scripts/memtest.sh <name> <gpu|nogpu> <bench|read> <pre-boot hog GiB> <hog GiB at t+45 s> <seconds> [shm GiB, default 8]
# EXEC_MIB=<n> moves n MiB of the 7 GiB under test from memcheck to execcheck.
# Needs the VM from scripts/setup.sh and, for `bench`, llama-bench built in the guest (poc/build-guest.sh).
# Boots a fresh VM and runs memcheck over 7 GiB of guest RAM (verify every 60 s; log on the
# virtio-fs share so it survives a guest hang), a guest workload (bench: llama-bench loop; read:
# re-read the model file over virtio-fs), a host monitor, and host memory pressure: one hog held
# from before boot, a second one added 45 s after the guest is reachable. Ends two minutes after a
# guest kernel fault shows on the console. Pressure always stops when this script exits.
# The host's own logs go to vm/memtest/<name>, which the guest cannot reach; the guest's logs stay in its
# share (vm/work/memtest/<name>). The host never writes into vm/work: guest root could plant symlinks there.
set -uo pipefail
main() {
  cd "$(dirname "$0")/.." || exit
  local name=$1 mode=$2 work=$3 prehog=$4 hog=$5 dur=$6 shm=${7:-8}
  local D=vm/memtest/$name G=/mnt/work/memtest/$name  # host logs; guest logs (vm/work/memtest/$name)
  if pgrep -x hog >/dev/null || pgrep -x mvgpu-host >/dev/null; then
    echo "refusing: a hog or a VM is already running"; return 1
  fi
  mkdir -p "$D"
  [ vm/hog -nt scripts/hog.c ] || cc -O2 -o vm/hog scripts/hog.c || return 1
  pids=()
  trap 'kill "${pids[@]}" 2>/dev/null; pkill -x hog' EXIT
  if [ "$prehog" -gt 0 ]; then
    vm/hog "$prehog" $((dur + 300)) > "$D/prehog.log" 2>&1 & pids+=($!)
    sleep 20
  fi
  local extra=; [ "$mode" = nogpu ] && extra=--no-gpu
  scripts/run.sh --shm-gb "$shm" --mem-gb 12 --cpus 8 $extra > "$D/host.log" 2>&1 &
  local vm=$!
  local _; for _ in $(seq 1 60); do scripts/ssh.sh true >/dev/null 2>&1 && break; sleep 5; done
  scripts/mount-work.sh > "$D/mount-work.log" 2>&1 || { echo "the guest could not mount /mnt/work"; return 1; }
  scripts/ssh.sh "mkdir -p $G" > /dev/null 2>&1 || { echo "the guest could not make $G"; return 1; }
  local vz; vz=$(pgrep -n -x com.apple.Virtualization.VirtualMachine)
  local t0; t0=$(date +%s)
  echo "start=$t0 mode=$mode shm=$shm exec_mib=${EXEC_MIB:-0} work=$work prehog=$prehog hog=$hog dur=$dur vz=$vz" > "$D/meta.txt"
  scripts/hostmon.sh "$D/hostmon.log" "$vz" & pids+=($!)
  local exec_mib=${EXEC_MIB:-0} mem_mib=$((7168 - ${EXEC_MIB:-0}))
  timeout 60 scripts/ssh.sh "gcc -O2 -o /home/spike/memcheck /mnt/spike/poc/memcheck.c && gcc -O2 -o /home/spike/execcheck /mnt/spike/poc/execcheck.c" > "$D/checks-build.log" 2>&1
  timeout 30 scripts/ssh.sh "sudo setsid nohup /home/spike/memcheck $mem_mib 60 $dur > $G/memcheck.log 2>&1 < /dev/null &"
  if [ "$exec_mib" -gt 0 ]; then
    timeout 30 scripts/ssh.sh "sudo setsid nohup /home/spike/execcheck $exec_mib 60 $dur > $G/execcheck.log 2>&1 < /dev/null &"
  fi
  sleep 45
  local w
  if [ "$work" = bench ]; then
    w='while [ $(date +%s) -lt '$((t0 + dur))' ]; do date +%s; ~/llama-build/bin/llama-bench -m /mnt/spike/poc/models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 128 -r 1 -o csv; done'
  else
    w='while [ $(date +%s) -lt '$((t0 + dur))' ]; do date +%s; cat /mnt/spike/poc/models/Qwen3-8B-Q4_K_M.gguf > /dev/null; done'
  fi
  timeout 30 scripts/ssh.sh "setsid nohup bash -c '$w' > $G/workload.log 2>&1 < /dev/null &"
  if [ "$hog" -gt 0 ]; then vm/hog "$hog" $((dur - 60)) > "$D/hog.log" 2>&1 & pids+=($!); fi
  local fault=
  while [ $(( $(date +%s) - t0 )) -lt $((dur + 60)) ]; do
    sleep 20
    if [ -z "$fault" ] && grep -qE "Unable to handle|Internal error|BUG:|soft lockup|rcu.*stall|Kernel panic" vm/console.log; then
      fault=$(date +%s); echo "fault seen at $fault (t+$((fault - t0)) s)" >> "$D/meta.txt"
    fi
    [ -n "$fault" ] && [ $(( $(date +%s) - fault )) -ge 120 ] && break
  done
  kill "${pids[@]}" 2>/dev/null; pkill -x hog
  cp vm/console.log "$D/console.log"
  timeout 20 scripts/ssh.sh "sudo dmesg" > "$D/dmesg.txt" 2>&1
  kill "$vm" 2>/dev/null; sleep 10; kill -9 "$vm" 2>/dev/null
  echo "end=$(date +%s)" >> "$D/meta.txt"
  echo "memtest $name done"
}
main "$@"
exit $?
