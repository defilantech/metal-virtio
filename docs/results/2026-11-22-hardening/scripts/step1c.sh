#!/bin/bash
# Task 12 Step 1, third and fourth boots: check.sh 2 with the corrected escape test (init's refusal is
# read at the next waiting call), then the same escape test against a host built with the init check
# removed (mutation), which must report RAN.
main() {
  cd ~/metal-virtio-hardening
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local T=vm/task12 M=$HOME/Library/Caches/metal-virtio/mut i
  pgrep -x mvgpu-host >/dev/null && { echo "refusing: a VM is running"; return 1; }
  oops() { grep -qE "Unable to handle|Internal error|BUG:|soft lockup|rcu.*stall|Kernel panic|Oops" "$1" 2>/dev/null; }
  step() { echo "$(date +%s) $*" >> $T/step1c.status; }
  waitssh() { for i in $(seq 1 120); do scripts/ssh.sh true >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
  down() { scripts/ssh.sh "sudo systemctl poweroff" >/dev/null 2>&1; for i in $(seq 1 30); do pgrep -x mvgpu-host >/dev/null || break; sleep 2; done; }
  : > $T/step1c.status
  nohup scripts/run.sh --shm-gb 8 --mem-gb 8 --cpus 8 > $T/host-c.log 2>&1 < /dev/null &
  waitssh; step "booted (hardened host)"
  timeout 1800 poc/mtlcpp/check.sh 2 > $T/check-final.log 2>&1; step "check-exit=$? $(tail -1 $T/check-final.log)"
  cp vm/check/escape.txt $T/escape-final.txt
  oops vm/console.log && step "OOPS (hardened boot)"
  down; step "hardened VM down"
  grep -q "^build-exit=0" $M/build.log || { step "mutation build missing: $(tail -1 $M/build.log)"; return 1; }
  codesign --force --sign - --entitlements host/vz.entitlements "$M/build/release/mvgpu-host" 2>/dev/null
  nohup "$M/build/release/mvgpu-host" run --disk vm/disk.raw --seed vm/seed.iso --efi-vars vm/efi-vars.fd \
    --share "$PWD" --work "$PWD/vm/work" --console vm/console-mut.log --shm-gb 8 --mem-gb 8 --cpus 8 > $T/host-mut.log 2>&1 < /dev/null &
  waitssh; step "booted (mutated host)"
  scripts/mount-work.sh
  scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && make -s OUT=/mnt/work/mtlcpp all 2>&1 | grep -E 'error' | head -3"  > $T/mut-build.txt 2>&1
  scripts/ssh.sh "cd /mnt/spike/poc/mtlcpp && /mnt/work/mtlcpp/escape" > $T/escape-mut.txt 2>&1
  step "mutation escape: $(grep 'init\] on a live' $T/escape-mut.txt | tr -s ' ') / $(tail -1 $T/escape-mut.txt)"
  oops vm/console-mut.log && step "OOPS (mutated boot)"
  down; step "step1c done"
}
main "$@"
