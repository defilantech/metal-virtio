#!/bin/bash
# NOTE: this is the script as run on 2026-12-05. It predates the README quickstart's /health wait
# loop (step 3 here uses curl --retry); quickstart-rerun.txt records the loop run on the same Mac.
# metal-virtio v0.1.0 on the M6, the way a new user would: fresh repo, apple/container 1.7.1 + the
# four patches built from source, the release kernel, the quickstart, then test-backend-ops and a
# native vs --gpus container A/B with models that fit in 32 GB.
set -u
D=$HOME/mv-v010-test
MODELS=${MODELS:?directory holding the GGUF models}
NB=$D/native/bin
log() { echo "== $(date +%T) $*"; }
main() {
  cd "$D"
  log "clone the repo"
  git clone -q metal-virtio.bundle metal-virtio || return 1
  log "apple/container 1.7.1 + patches (README step 1)"
  git clone -q --branch 1.7.1 https://github.com/apple/container.git container 2>&1 | tail -2
  cd container
  if ! git am -q ../metal-virtio/container/*.patch 2> ../am.err; then
    log "git am failed as written: $(head -3 ../am.err | tr '\n' ' ')"
    git am --abort 2>/dev/null
    git -c user.name=tester -c user.email=tester@invalid am -q ../metal-virtio/container/*.patch || return 1
    log "git am worked with a commit identity set"
  fi
  local t0=$(date +%s)
  make BUILD_CONFIGURATION=release container > ../build.log 2>&1 || { log "BUILD FAILED"; tail -40 ../build.log; return 1; }
  log "build ok in $(( $(date +%s) - t0 ))s with $(xcode-select -p)"
  bin/container --version
  log "switch services to this build"
  "${OLD_CONTAINER:-container}" system stop 2>&1 | tail -1
  bin/container system start --install-root "$PWD" --enable-kernel-install 2>&1 | tail -2
  bin/container image load -i ../img-qwen4.tar 2>&1 | tail -1
  bin/container image load -i ../img-qwen4-test.tar 2>&1 | tail -1
  # stand-in for the ghcr image the quickstart pulls
  bin/container image tag llmkube-llama-mtlv:qwen4 ghcr.io/defilantech/llmkube-llama-mtlv:e339c7d
  log "README step 2: kernel and checksum"
  cp ../release/vmlinux-arm64-gpu ../release/SHA256SUMS .
  grep ' vmlinux-arm64-gpu$' SHA256SUMS | shasum -a 256 -c - || return 1
  log "README step 3: llama-server on the GPU"
  bin/container run -d --name llm --gpus all --kernel ./vmlinux-arm64-gpu --cpus 4 --memory 8g \
    -v "$MODELS":/models:ro -p 127.0.0.1:8080:8080 \
    ghcr.io/defilantech/llmkube-llama-mtlv:e339c7d \
    -m /models/Qwen3-0.6B-Q8_0.gguf -ngl 99 --host 0.0.0.0 --port 8080 2>&1 | tail -1
  curl -s --retry 10 --retry-connrefused http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
    -d '{"messages":[{"role":"user","content":"Say hello in five words."}],"max_tokens":40}' \
    | grep -o '"predicted_per_second":[0-9.]*'
  bin/container system logs --last 5m | grep 'gpu: ctx' | tail -2 | cut -c1-200
  bin/container rm -f llm > /dev/null 2>&1
  log "test-backend-ops native"
  DYLD_LIBRARY_PATH=$NB $NB/test-backend-ops -b MTL0 > ../tbo-native.txt 2>&1; echo "exit=$?"
  log "test-backend-ops in a --gpus container"
  bin/container run --rm --gpus all --kernel ./vmlinux-arm64-gpu --cpus 8 --memory 8g \
    --entrypoint /app/test-backend-ops llmkube-llama-mtlv:qwen4-test -b MTL0 > ../tbo-container.txt 2>&1; echo "exit=$?"
  for x in native container; do
    sed -E 's/\x1b\[[0-9;]*m//g' ../tbo-$x.txt | grep -E ': OK$' | sed -E 's/ +/ /g' | sort > ../$x.pass
    echo "$x: passed=$(wc -l < ../$x.pass) failed=$(sed -E 's/\x1b\[[0-9;]*m//g' ../tbo-$x.txt | grep -c ': FAIL') $(sed -E 's/\x1b\[[0-9;]*m//g' ../tbo-$x.txt | grep -E 'tests passed' | head -1)"
  done
  echo "passing names differing: $(diff ../native.pass ../container.pass | grep -c '^[<>]')"
  for m in Qwen3-8B-Q4_K_M google_gemma-3-12b-it-Q5_K_M; do
    log "A/B $m, 5 interleaved rounds"
    for r in 1 2 3 4 5; do
      DYLD_LIBRARY_PATH=$NB $NB/llama-bench -m "$MODELS/$m.gguf" -p 512 -n 128 -fa 1 -r 3 -o md 2>/dev/null > ../ab-$m-native-$r.md
      bin/container run --rm --gpus all --kernel ./vmlinux-arm64-gpu --cpus 8 --memory 16g -v "$MODELS":/models:ro \
        --entrypoint /app/llama-bench llmkube-llama-mtlv:qwen4 -m /models/$m.gguf -p 512 -n 128 -fa 1 -r 3 -o md 2>/dev/null > ../ab-$m-container-$r.md
      echo "round $r native:    $(grep -E 'pp512|tg128' ../ab-$m-native-$r.md | awk -F'|' '{printf "%s %s  ", $(NF-2), $(NF-1)}')"
      echo "round $r container: $(grep -E 'pp512|tg128' ../ab-$m-container-$r.md | awk -F'|' '{printf "%s %s  ", $(NF-2), $(NF-1)}')"
    done
  done
  log "done"
}
main
