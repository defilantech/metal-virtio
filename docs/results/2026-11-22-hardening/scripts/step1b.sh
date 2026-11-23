#!/bin/bash
# Task 12 Step 1, second boot: check.sh 2 (the first boot's check.sh stopped at the native build,
# metal-cpp not fetched yet), then poc/mlx/repeat.sh 100 with the MLX binary check.sh just relinked.
main() {
  cd ~/metal-virtio-hardening
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local T=vm/task12 i
  if pgrep -x mvgpu-host >/dev/null || pgrep -x hog >/dev/null; then echo "refusing: a VM or hog is running"; return 1; fi
  oops() { grep -qE "Unable to handle|Internal error|BUG:|soft lockup|rcu.*stall|Kernel panic|Oops" vm/console.log 2>/dev/null; }
  step() { echo "$(date +%s) $*" >> $T/step1b.status; }
  : > $T/step1b.status
  step "start: $(memory_pressure | tail -1) swap: $(sysctl -n vm.swapusage)"
  nohup scripts/run.sh --shm-gb 8 --mem-gb 8 --cpus 8 > $T/host-b.log 2>&1 < /dev/null &
  for i in $(seq 1 120); do scripts/ssh.sh true >/dev/null 2>&1 && break; sleep 5; done
  step "booted: $(scripts/ssh.sh 'uname -r; getconf PAGESIZE' | tr '\n' ' ')"
  timeout 1800 poc/mtlcpp/check.sh 2 > $T/check.log 2>&1; step "check-exit=$? $(tail -1 $T/check.log)"
  oops && { step "OOPS after check"; return 1; }
  poc/mlx/repeat.sh 100 > $T/repeat-b.log 2>&1; step "repeat: $(tail -1 $T/repeat-b.log)"
  oops && { step "OOPS during repeat"; return 1; }
  scripts/ssh.sh "sudo systemctl poweroff" >/dev/null 2>&1; for i in $(seq 1 30); do pgrep -x mvgpu-host >/dev/null || break; sleep 2; done
  step "step1b done: $(memory_pressure | tail -1) swap: $(sysctl -n vm.swapusage)"
}
main "$@"
