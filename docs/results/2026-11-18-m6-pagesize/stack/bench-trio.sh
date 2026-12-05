#!/bin/bash
# Back-to-back llama-bench, same conditions: native, 16K guest, 4K guest, native again.
# Qwen3-8B Q4_K_M, pp512/tg128, -r 3 (the commands from the earlier runs). Output bench-trio-*.md.
main() {
  cd ~/metal-virtio-m6
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local D=vm/pagesize i k
  if pgrep -x mvgpu-host >/dev/null || pgrep -x hog >/dev/null; then echo "refusing: a VM or hog is running"; return 1; fi
  : > $D/bench-trio.status
  nat() { poc/llama.cpp-native/build/bin/llama-bench -m poc/models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 128 -r 3 -o md 2>/dev/null > $D/bench-trio-$1.md; echo "$(date +%s) $1 swap=$(sysctl -n vm.swapusage | awk "{print \$6}")" >> $D/bench-trio.status; }
  nat native1
  for k in 16k 4k; do
    DISK=vm/disk-$k.raw EFI=vm/efi-vars-$k.fd CONSOLE=$D/console-trio-$k.log nohup scripts/run-disk.sh --shm-gb 8 --mem-gb 8 --cpus 8 > $D/host-trio-$k.log 2>&1 < /dev/null &
    for i in $(seq 1 40); do scripts/ssh.sh true >/dev/null 2>&1 && break; sleep 5; done
    scripts/ssh.sh "~/llama-build/bin/llama-bench -m /mnt/spike/poc/models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 128 -r 3 -o md 2>/dev/null" > $D/bench-trio-$k.md
    echo "$(date +%s) $k $(scripts/ssh.sh "uname -r; getconf PAGESIZE" | tr "\n" " ") swap=$(sysctl -n vm.swapusage | awk "{print \$6}")" >> $D/bench-trio.status
    scripts/ssh.sh "sudo systemctl poweroff" >/dev/null 2>&1; for i in $(seq 1 30); do pgrep -x mvgpu-host >/dev/null || break; sleep 2; done
    pgrep -x mvgpu-host >/dev/null && { echo "VM did not stop" >> $D/bench-trio.status; return 1; }
  done
  nat native2
  echo "$(date +%s) bench-trio done" >> $D/bench-trio.status
}
main "$@"
