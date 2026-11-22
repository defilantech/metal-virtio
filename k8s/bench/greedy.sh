#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}                                   # container CLI built from ../../container
K=${GPU_KERNEL:?set GPU_KERNEL to a kernel from ../../kernel (gpu.fragment)}
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
NB=$REPO/poc/llama.cpp-native/build/bin
mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }
NODE_IP=$(mk get node "$NODE" -o json | jq -r '[.status.addresses[] | select(.type=="InternalIP")][0].address')
# Greedy output, native vs --gpus container (llama-simple), and native llama-server vs the LLMKube pod
# (temperature 0 chat completion). Prints sha256 of each output and whether they match.
set -u
S=$1
PROMPT="The first version of the Linux kernel was released in"
for spec in "Qwen3-0.6B-Q8_0 64" "Qwen3.8-27B-Q4_K_M 48"; do
  m=${spec% *}; n=${spec#* }
  "$NB/llama-simple" -m "$MD/$m.gguf" -n "$n" "$PROMPT" > "$S/greedy-native-$m.txt" 2>/dev/null
  "$C" run --rm --name greedy --gpus all --kernel "$K" --cpus 8 --memory 16g -v "$MD:/models:ro" llmkube-llama-mtlv:test \
    /app/llama-simple -m "/models/$m.gguf" -n "$n" "$PROMPT" > "$S/greedy-container-$m.txt" 2>/dev/null
  a=$(shasum -a 256 < "$S/greedy-native-$m.txt" | cut -c1-16); b=$(shasum -a 256 < "$S/greedy-container-$m.txt" | cut -c1-16)
  echo "llama-simple $m n=$n: native=$a container=$b bytes=$(wc -c < "$S/greedy-native-$m.txt")/$(wc -c < "$S/greedy-container-$m.txt") $([ "$a" = "$b" ] && echo IDENTICAL || echo DIFFERENT)"
done
# Serving path: same temperature-0 request to native llama-server and the LLMKube pod.
REQ=$REPO/k8s/out/greedy-chat.json
cat > "$REQ" <<'J'
{"messages": [{"role": "user", "content": "List the planets of the solar system with one fact each."}], "max_tokens": 200, "temperature": 0, "seed": 1, "chat_template_kwargs": {"enable_thinking": false}}
J
"$NB/llama-server" --model "$MD/Qwen3.8-27B-Q4_K_M.gguf" --port 18080 --host 127.0.0.1 --n-gpu-layers 99 --ctx-size 8192 > "$S/greedy-native-server.log" 2>&1 &
PID=$!
for i in $(seq 1 120); do curl -sf http://127.0.0.1:18080/health >/dev/null && break; sleep 1; done
curl -s http://127.0.0.1:18080/v1/chat/completions -H 'Content-Type: application/json' -d @"$REQ" | jq -r '.choices[0].message.content' > "$S/greedy-chat-native.txt"
kill $PID; wait $PID 2>/dev/null
curl -s http://$NODE_IP:30827/v1/chat/completions -H 'Content-Type: application/json' -d @"$REQ" | jq -r '.choices[0].message.content' > "$S/greedy-chat-pod.txt"
a=$(shasum -a 256 < "$S/greedy-chat-native.txt" | cut -c1-16); b=$(shasum -a 256 < "$S/greedy-chat-pod.txt" | cut -c1-16)
echo "chat temp0 27B: native-server=$a pod=$b bytes=$(wc -c < "$S/greedy-chat-native.txt")/$(wc -c < "$S/greedy-chat-pod.txt") $([ "$a" = "$b" ] && echo IDENTICAL || echo DIFFERENT)"
