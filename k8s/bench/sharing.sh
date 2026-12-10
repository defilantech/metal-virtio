#!/bin/bash
REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}                                   # container CLI built from ../../container
K=${GPU_KERNEL:?set GPU_KERNEL to a kernel from ../../kernel (gpu.fragment)}
MD=${MODELS:-$REPO/poc/models}
NODE=${NODE:-macnode}                                       # container machine running the microk8s node
mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }
NODE_IP=$(mk get node "$NODE" -o json | jq -r '[.status.addresses[] | select(.type=="InternalIP")][0].address')
# A) two --gpus containers at once (two VMs, two devices, one host GPU)
# B) two LLMKube pods in one node VM sharing its device (device plugin count 2)
set -u
# shellcheck disable=SC2034
S=$1; O=$2
mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }
echo "== A: two concurrent GPU containers, Qwen3-8B llama-bench -p 512 -n 128 -r 3"
for n in 1 2; do
  "$C" run --rm --name share$n --gpus all --kernel "$K" --cpus 8 --memory 16g -v "$MD:/models:ro" --entrypoint /app/llama-bench \
    llmkube-llama-mtlv:dev -m /models/Qwen3-8B-Q4_K_M.gguf -p 512 -n 128 -r 3 2>/dev/null | grep -E '^\| qwen' | sed "s/^/container$n /" &
done
wait
echo "== B: two pods (8B + 27B) sharing the node VM's GPU"
# Two mtlv tenants on one device: the machine needs --gpu-allow-shared-mtlv (the device refuses a
# second mtlv context otherwise), and the two are not isolated from each other.
sed 's/count: 1/count: 2/' "$REPO/k8s/manifests/10-device-plugin.yaml" > "$O/device-plugin-count2.yaml"
mk apply -f "$O/device-plugin-count2.yaml" | tail -1
mk -n kube-system rollout status ds/metal-gpu-device-plugin --timeout=120s | tail -1
for _ in $(seq 1 30); do a=$(mk get node "$NODE" -o json | jq -r '.status.allocatable["devic.es/metal-gpu"]'); [ "$a" = 2 ] && break; sleep 2; done
echo "allocatable devic.es/metal-gpu=$a"
echo '{"spec":{"replicas":1}}' > "$O/scale1.json"
mk -n metal-virtio patch inferenceservice qwen3-8b-mtlv --type=merge --patch-file "$O/scale1.json" | tail -1
for _ in $(seq 1 60); do p=$(mk -n metal-virtio get inferenceservice qwen3-8b-mtlv -o json | jq -r .status.phase); [ "$p" = Ready ] && break; sleep 3; done
echo "8B phase=$p; 27B phase=$(mk -n metal-virtio get inferenceservice qwen38-27b-mtlv -o json | jq -r .status.phase)"
IP8=$(mk -n metal-virtio get svc qwen3-8b-mtlv -o json | jq -r .spec.clusterIP)
cat > "$O/share8.json" <<'J'
{"messages": [{"role": "user", "content": "Name three uses of a GPU in one sentence."}], "max_tokens": 60, "temperature": 0, "chat_template_kwargs": {"enable_thinking": false}}
J
cp "$O/share8.json" "$O/share27.json"
( "$C" machine run -n "$NODE" -- curl -s -m 120 "http://$IP8:8080/v1/chat/completions" -H Content-Type:application/json -d @"$O/share8.json" | jq -c '{svc: "8B", tokens: .usage.completion_tokens, gen_tps: .timings.predicted_per_second}' ) &
( curl -s -m 120 http://$NODE_IP:30827/v1/chat/completions -H 'Content-Type: application/json' -d @"$O/share27.json" | jq -c '{svc: "27B", tokens: .usage.completion_tokens, gen_tps: .timings.predicted_per_second}' ) &
wait
echo "host contexts for macnode (expect two llama-server contexts):"
"$C" system logs --last 10m 2>&1 | grep 'uuid=macnode' | grep -E 'ctx [0-9]+ created' | sed -E 's/^.* (gpu: ctx [0-9]+ created [^[]*).*/\1/' | tail -3
echo "-- restore: 8B to 0 replicas, device plugin count 1"
echo '{"spec":{"replicas":0}}' > "$O/scale0.json"
mk -n metal-virtio patch inferenceservice qwen3-8b-mtlv --type=merge --patch-file "$O/scale0.json" | tail -1
mk apply -f "$REPO/k8s/manifests/10-device-plugin.yaml" | tail -1
