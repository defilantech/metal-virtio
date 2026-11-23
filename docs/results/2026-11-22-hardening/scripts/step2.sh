#!/bin/bash
# Task 12 Step 2: apple/container 1.7.1 + container/0001-0003 (built in ~/container-metal-gpu/container-hardened).
# Assumes macnode is stopped. Stops the old fork's services, starts the hardened build, runs the checks,
# then stops it again (restoring the old fork and macnode is done separately).
main() {
  cd ~/metal-virtio-hardening
  export PATH=/usr/bin:/bin:/usr/sbin:/sbin
  local T=vm/task12 X=vm/task12/ctr H=~/container-metal-gpu/container-hardened OLD=~/container-metal-gpu/container
  local C=$H/bin/container K=~/container-metal-gpu/kernel/vmlinux-arm64-gpu-k8s R=vm/ref s p
  step() { echo "$(date +%s) $*" >> $T/step2.status; }
  : > $T/step2.status
  pgrep -x com.apple.Virtualization.VirtualMachine >/dev/null && { step "refusing: a VM is running"; return 1; }
  $OLD/bin/container system stop > $X/old-stop.log 2>&1; step "old system stop exit=$?"
  (cd $H && bin/container system start --install-root "$PWD" --disable-kernel-install) > $X/start.log 2>&1; step "hardened system start exit=$?"
  for p in $(pgrep -x container-apiserver); do step "apiserver: $(ps -p $p -o comm=)"; done
  $C run --rm --gpus all --kernel $K docker.io/library/debian:trixie-slim ls -l /dev/dri > $X/dri.txt 2>&1; step "dev/dri exit=$? $(tr '\n' ' ' < $X/dri.txt | cut -c1-200)"
  local V="-v $PWD/vm/work/llama-bin:/llama:ro -v $PWD/poc/models:/models:ro"
  $C run --rm --gpus all --kernel $K --cpus 8 --memory 8g $V -e LD_LIBRARY_PATH=/llama docker.io/library/debian:trixie-slim /llama/test-backend-ops -b MTL0 > $X/tbo-container.txt 2>&1; step "tbo container exit=$?"
  s=$(sed -E "s/\x1b\[[0-9;]*m//g" $X/tbo-container.txt)
  echo "$s" | grep -E ": OK$" | sed -E "s/ +/ /g" | sort > $X/tbo-container.pass
  step "tbo container: passed=$(wc -l < $X/tbo-container.pass) failed=$(echo "$s" | grep -c ": FAIL") native_passed=$(wc -l < $T/tbo-native.pass) name_diff=$(diff $X/tbo-container.pass $T/tbo-native.pass | grep -c "^[<>]") summary=$(echo "$s" | grep -E "tests passed" | head -1)"
  local P="Write a short paragraph about the history of the Linux kernel." f
  for f in Qwen3-0.6B-Q8_0 Qwen3-8B-Q4_K_M; do
    $C run --rm --gpus all --kernel $K --cpus 8 --memory 8g $V -e LD_LIBRARY_PATH=/llama docker.io/library/debian:trixie-slim /llama/llama-simple -m /models/$f.gguf -n 64 "$P" > $X/greedy-container-$f.txt 2> $X/greedy-container-$f.err
    cmp -s $R/greedy-native-$f.txt $X/greedy-container-$f.txt && s=identical || s=DIFFERENT
    step "greedy container $f 64 tokens vs native: $s ($(wc -c < $X/greedy-container-$f.txt) bytes)"
  done
  mkdir -p $X/default $X/shared
  $C run --rm --gpus all --kernel $K --cpus 8 --memory 12g $V -v $PWD/$X:/t:ro -v $PWD/$X/default:/out docker.io/library/debian:trixie-slim /bin/sh /t/tenants.sh > $X/default/run.txt 2>&1
  step "two mtlv processes, default: $(tr '\n' ' ' < $X/default/run.txt) second: $(grep -iE 'error|fail|refus|t/s' $X/default/second.txt | head -3 | tr '\n' ' ' | cut -c1-300)"
  $C run --rm --gpus all --gpu-allow-shared-mtlv --kernel $K --cpus 8 --memory 12g $V -v $PWD/$X:/t:ro -v $PWD/$X/shared:/out docker.io/library/debian:trixie-slim /bin/sh /t/tenants.sh > $X/shared/run.txt 2>&1
  step "two mtlv processes, --gpu-allow-shared-mtlv: $(tr '\n' ' ' < $X/shared/run.txt) second: $(grep -E 't/s|tg16|pp64' $X/shared/second.txt | tail -2 | tr '\n' ' ' | cut -c1-300)"
  $C system logs --last 30m > $X/system-logs.txt 2>&1 || true
  step "gpu log lines: $(grep -c 'gpu:' $X/system-logs.txt) mtlv refusals: $(grep -ciE 'mtlv.*(refus|tenant)|(refus|tenant).*mtlv' $X/system-logs.txt)"
  $C system stop > $X/stop.log 2>&1; step "hardened system stop exit=$?"
  step "step2 done"
}
main "$@"
