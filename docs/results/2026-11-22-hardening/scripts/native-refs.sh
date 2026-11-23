#!/bin/bash
# Task 12: native references, regenerated on this host, kept host-only (vm/ref, vm/mlx/ref).
main() {
  cd ~/metal-virtio-hardening
  export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
  local T=vm/task12 R=vm/ref M=vm/mlx/ref
  step() { echo "$(date +%s) $*" >> $T/native-refs.status; }
  : > $T/native-refs.status
  ( cd vm/mlx/native && ./mlx_check-native ) > $M/native.txt 2> $T/mlx-native.err; step "mlx_check native exit=$? lines=$(wc -l < $M/native.txt)"
  ( cd vm/mlx/native && ./mlx_llm-native ../../models/SmolLM2-360M 32 504 3575 282 4649 314 ) > $M/llm-native.txt 2> $T/llm-native.err; step "mlx_llm native exit=$? $(grep -o 'decode.*' $T/llm-native.err | head -1)"
  local P="Write a short paragraph about the history of the Linux kernel." f
  for f in Qwen3-0.6B-Q8_0 Qwen3-8B-Q4_K_M; do
    poc/llama.cpp-native/build/bin/llama-simple -m poc/models/$f.gguf -n 64 "$P" 2>/dev/null > $R/greedy-native-$f.txt; step "greedy native $f exit=$? bytes=$(wc -c < $R/greedy-native-$f.txt)"
  done
  poc/llama.cpp-native/build/bin/test-backend-ops -b MTL0 > $R/tbo-native.txt 2>&1; step "tbo native exit=$? $(sed -E 's/\x1b\[[0-9;]*m//g' $R/tbo-native.txt | grep -E 'tests passed' | head -1)"
  step done
}
main "$@"
