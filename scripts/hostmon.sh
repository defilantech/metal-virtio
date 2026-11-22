#!/bin/bash
# hostmon.sh <out> <vz pid>: host memory state every 10 s; the VM process's resident/swapped every 30 s.
out=$1 vz=$2 n=0
while :; do
  t=$(date +%s)
  free=$(memory_pressure -Q | awk -F': ' '/percentage/{print $2}')
  swap=$(sysctl -n vm.swapusage | awk '{print $6}')
  vs=$(vm_stat | awk '/^Swapins/{a=$2}/^Swapouts/{b=$2}/^Compressions/{c=$2}/^Decompressions/{d=$2} END{print a,b,c,d}' | tr -d .)
  line="$t free=$free swapused=$swap swapin/out/comp/decomp=$vs"
  if [ $((n % 3)) -eq 0 ]; then
    line="$line vz(virt,res,dirty,swapped)=$(vmmap --summary "$vz" 2>/dev/null | awk '/^TOTAL/{print $2","$3","$4","$5; exit}')"
  fi
  echo "$line" >> "$out"
  n=$((n + 1))
  sleep 10
done
