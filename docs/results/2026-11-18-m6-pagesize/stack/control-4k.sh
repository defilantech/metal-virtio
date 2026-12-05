#!/bin/bash
# The 16K functional run, repeated on the 4K disk (same commands, same order): check.sh 2,
# greedy vs native, test-backend-ops -b MTL0, llama-bench. Output suffix 4k2 (the first 4K
# control panicked; its files stay as they are). Stops early if the guest kernel oopses.
main() {
  cd ~/metal-virtio-m6
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local D=vm/pagesize S=4k2 i f n m r
  if pgrep -x mvgpu-host >/dev/null || pgrep -x hog >/dev/null; then echo "refusing: a VM or hog is running"; return 1; fi
  oops() { grep -qE "Unable to handle|Internal error|BUG:|soft lockup|rcu.*stall|Kernel panic" $D/console-$S-gpu.log; }
  step() { echo "$(date +%s) $*" >> $D/control-$S.status; }
  : > $D/control-$S.status
  DISK=vm/disk-4k.raw EFI=vm/efi-vars-4k.fd CONSOLE=$D/console-$S-gpu.log nohup scripts/run-disk.sh --shm-gb 8 --mem-gb 8 --cpus 8 > $D/host-$S-gpu.log 2>&1 < /dev/null &
  for i in $(seq 1 40); do scripts/ssh.sh true >/dev/null 2>&1 && break; sleep 5; done
  scripts/ssh.sh "uname -r; getconf PAGESIZE" > $D/guest-kernel-$S.txt 2>&1
  step "booted: $(tr "\n" " " < $D/guest-kernel-$S.txt) swap: $(sysctl -n vm.swapusage)"
  timeout 900 poc/mtlcpp/check.sh 2 > $D/check-$S.log 2>&1; step "check-exit=$? $(tail -1 $D/check-$S.log)"
  oops && { step "OOPS after check"; return 1; }
  P="Write a short paragraph about the history of the Linux kernel."
  for m in Qwen3-0.6B-Q8_0:64 Qwen3-8B-Q4_K_M:48; do f=${m%%:*}; n=${m##*:}
    scripts/ssh.sh "~/llama-build/bin/llama-simple -m /mnt/spike/poc/models/$f.gguf -n $n \"$P\" 2>/dev/null" > $D/greedy-$S-$f.txt
    cmp -s $D/greedy-native-$f.txt $D/greedy-$S-$f.txt && r=identical || r=DIFFERENT; step "greedy $f $n tokens vs native: $r ($(wc -c < $D/greedy-$S-$f.txt) bytes)"
    oops && { step "OOPS during greedy $f"; return 1; }
  done
  scripts/ssh.sh "setsid nohup bash -c \"~/llama-build/bin/test-backend-ops -b MTL0 > /mnt/spike/vm/pagesize/tbo-$S.txt 2>&1; echo tbo-exit=\\\$? >> /mnt/spike/vm/pagesize/tbo-$S.txt\" > /dev/null 2>&1 < /dev/null &"
  for i in $(seq 1 216); do grep -q "^tbo-exit=" $D/tbo-$S.txt 2>/dev/null && break; oops && break; sleep 5; done
  local s; s=$(sed -E "s/\x1b\[[0-9;]*m//g" $D/tbo-$S.txt)
  echo "$s" | grep -E ": OK$" | sed -E "s/ +/ /g" | sort > $D/tbo-$S.pass
  sed -E "s/\x1b\[[0-9;]*m//g" vm/llama-v1/tbo-native-metal.txt | grep -E ": OK$" | sed -E "s/ +/ /g" | sort > $D/tbo-native.pass
  step "tbo: $(grep "^tbo-exit=" $D/tbo-$S.txt) passed=$(wc -l < $D/tbo-$S.pass) failed=$(echo "$s" | grep -c ": FAIL") native_passed=$(wc -l < $D/tbo-native.pass) name_diff=$(diff $D/tbo-$S.pass $D/tbo-native.pass | grep -c "^[<>]") summary=$(echo "$s" | grep -E "tests passed" | head -1)"
  oops && { step "OOPS during test-backend-ops"; return 1; }
  scripts/ssh.sh "~/llama-build/bin/llama-bench -m /mnt/spike/poc/models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 128 -r 3 -o md 2>/dev/null" > $D/bench-$S.md
  step "bench: $(grep -E "pp512|tg128" $D/bench-$S.md | awk -F"|" "{printf \"%s %s; \", \$(NF-2), \$(NF-1)}")"
  oops && { step "OOPS during bench"; return 1; }
  scripts/ssh.sh "sudo systemctl poweroff" >/dev/null 2>&1; for i in $(seq 1 30); do pgrep -x mvgpu-host >/dev/null || break; sleep 2; done
  step "control-4k done swap: $(sysctl -n vm.swapusage)"
}
main "$@"
