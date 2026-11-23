#!/bin/bash
# Task 12 Step 1: the standalone VM with the hardened harness (scripts/run.sh), then check.sh 2,
# greedy vs native, test-backend-ops -b MTL0, poc/mlx/repeat.sh 100, scripts/bench-interleaved.sh.
# References are host-only (vm/ref, vm/mlx/ref); guest output lands in vm/work. Stops on a guest oops.
main() {
  cd ~/metal-virtio-hardening
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local T=vm/task12 R=vm/ref i f s
  if pgrep -x mvgpu-host >/dev/null || pgrep -x hog >/dev/null; then echo "refusing: a VM or hog is running"; return 1; fi
  oops() { grep -qE "Unable to handle|Internal error|BUG:|soft lockup|rcu.*stall|Kernel panic|Oops" vm/console.log 2>/dev/null; }
  step() { echo "$(date +%s) $*" >> $T/step1.status; }
  : > $T/step1.status
  step "start: $(memory_pressure | tail -1) swap: $(sysctl -n vm.swapusage)"
  nohup scripts/run.sh --shm-gb 8 --mem-gb 8 --cpus 8 > $T/host.log 2>&1 < /dev/null &
  for i in $(seq 1 120); do scripts/ssh.sh true >/dev/null 2>&1 && break; sleep 5; done
  scripts/ssh.sh "uname -r; getconf PAGESIZE" > $T/guest-kernel.txt 2>&1
  step "booted: $(tr '\n' ' ' < $T/guest-kernel.txt)"
  grep -iE "refusing|error" $T/host.log | head -3 | while read -r l; do step "host: $l"; done
  scripts/mount-work.sh; step "mount-work exit=$?"
  timeout 1500 poc/mtlcpp/check.sh 2 > $T/check.log 2>&1; step "check-exit=$? $(tail -1 $T/check.log)"
  oops && { step "OOPS after check"; return 1; }
  local P="Write a short paragraph about the history of the Linux kernel."
  for f in Qwen3-0.6B-Q8_0 Qwen3-8B-Q4_K_M; do
    scripts/ssh.sh "~/llama-build/bin/llama-simple -m /mnt/spike/poc/models/$f.gguf -n 64 \"$P\" 2>/dev/null" > $T/greedy-guest-$f.txt
    cmp -s $R/greedy-native-$f.txt $T/greedy-guest-$f.txt && s=identical || s=DIFFERENT
    step "greedy $f 64 tokens vs native: $s ($(wc -c < $T/greedy-guest-$f.txt) bytes)"
    oops && { step "OOPS during greedy $f"; return 1; }
  done
  scripts/ssh.sh "mkdir -p /mnt/work/task12; setsid nohup bash -c \"~/llama-build/bin/test-backend-ops -b MTL0 > /mnt/work/task12/tbo-guest.txt 2>&1; echo tbo-exit=\\\$? >> /mnt/work/task12/tbo-guest.txt\" > /dev/null 2>&1 < /dev/null &"
  for i in $(seq 1 360); do grep -q "^tbo-exit=" vm/work/task12/tbo-guest.txt 2>/dev/null && break; oops && break; sleep 5; done
  s=$(sed -E "s/\x1b\[[0-9;]*m//g" vm/work/task12/tbo-guest.txt)
  echo "$s" | grep -E ": OK$" | sed -E "s/ +/ /g" | sort > $T/tbo-guest.pass
  sed -E "s/\x1b\[[0-9;]*m//g" $R/tbo-native.txt | grep -E ": OK$" | sed -E "s/ +/ /g" | sort > $T/tbo-native.pass
  step "tbo: $(grep "^tbo-exit=" vm/work/task12/tbo-guest.txt) passed=$(wc -l < $T/tbo-guest.pass) failed=$(echo "$s" | grep -c ": FAIL") native_passed=$(wc -l < $T/tbo-native.pass) name_diff=$(diff $T/tbo-guest.pass $T/tbo-native.pass | grep -c "^[<>]") summary=$(echo "$s" | grep -E "tests passed" | head -1)"
  oops && { step "OOPS during test-backend-ops"; return 1; }
  poc/mlx/repeat.sh 100 > $T/repeat.log 2>&1; step "repeat: $(tail -1 $T/repeat.log)"
  oops && { step "OOPS during repeat"; return 1; }
  OUT=$T/bench scripts/bench-interleaved.sh > $T/bench.log 2>&1; step "bench: $(tail -1 $T/bench.log)"
  oops && { step "OOPS during bench"; return 1; }
  scripts/ssh.sh "rm -rf /mnt/work/llama-bin; mkdir -p /mnt/work/llama-bin && cp -a ~/llama-build/bin/. /mnt/work/llama-bin/ && cp -L /usr/lib/aarch64-linux-gnu/libgomp.so.1 /mnt/work/llama-bin/" > $T/llama-bin.log 2>&1; step "llama-bin copied for step 2: exit=$? files=$(ls vm/work/llama-bin | wc -l)"
  scripts/ssh.sh "sudo systemctl poweroff" >/dev/null 2>&1; for i in $(seq 1 30); do pgrep -x mvgpu-host >/dev/null || break; sleep 2; done
  step "step1 done: $(memory_pressure | tail -1) swap: $(sysctl -n vm.swapusage)"
}
main "$@"
