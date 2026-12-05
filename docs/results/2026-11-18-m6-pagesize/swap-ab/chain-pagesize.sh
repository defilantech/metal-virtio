#!/bin/bash
# 4K vs 16K guest pages under heavy host swap: the rot-X runs (no GPU device, read workload,
# 16 + 16 GiB of host pressure, 240 s), alternating the two disk clones, which differ only in the
# kernel: Debian 6.12.117 arm64 (4K) and arm64-16k. The order flips each round.
# usage: chain-pagesize.sh [rounds, default 6] [first round, default 1]
main() {
  cd ~/metal-virtio-m6
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local rounds=${1:-6} first=${2:-1} i k order
  for i in $(seq "$first" $((first + rounds - 1))); do
    if [ $((i % 2)) = 1 ]; then order="4k 16k"; else order="16k 4k"; fi
    for k in $order; do
      DISK=vm/disk-$k.raw EFI=vm/efi-vars-$k.fd vm/memtest/memtest-k.sh ps-$k-$i nogpu read 16 16 240 8 > vm/memtest/ps-$k-$i.out 2>&1
      echo "$(date +%s) ps-$k-$i: $(grep -h "fault seen" vm/memtest/ps-$k-$i/meta.txt 2>/dev/null || echo clean)" >> vm/memtest/chain-pagesize.out
      sleep 45
    done
  done
  echo "chain-pagesize done rounds $first-$((first + rounds - 1))" >> vm/memtest/chain-pagesize.out
}
main "$@"
