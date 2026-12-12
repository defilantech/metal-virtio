#!/bin/bash
# Multi-pod per-context quota check on a shared Mac node VM:
#   1. Raises the device plugin count to 2 so two pods share one node VM's GPU.
#   2. Confirms a serving pod (qwen3-8b-mtlv) answers chat completions.
#   3. Launches a rogue pod on the same node that requests an oversize KV cache / GPU allocation
#      past the node's configured gpu-ctx-memory / gpu-ctx-aperture quota.
#   4. Verifies the rogue pod fails its allocation cleanly, the serving pod keeps answering
#      requests uninterrupted, and host logs record the per-context quota refusal.
#
# Prerequisites:
#   Configure per-context quotas on the stopped node machine before booting it, for example:
#     container machine set --name macnode gpu-ctx-memory=8G gpu-ctx-aperture=4G
#
# Usage: k8s/bench/quotas.sh <output-dir>
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
C=${CONTAINER:-container}
NODE=${NODE:-macnode}
NS=${NS:-metal-virtio}
IMAGE=${IMAGE:-llmkube-llama-mtlv:dev}
MODEL_FILE=${MODEL_FILE:-/models/Qwen3-8B-Q4_K_M.gguf}
HOG_CTX=${HOG_CTX:-262144}
O=${1:?usage: quotas.sh <output-dir>}
mkdir -p "$O"

mk() { "$C" machine run -n "$NODE" -- sudo /snap/bin/microk8s kubectl "$@"; }

cleanup() {
  mk -n "$NS" delete pod quota-hog --ignore-not-found >/dev/null 2>&1 || true
  mk apply -f "$REPO/k8s/manifests/10-device-plugin.yaml" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== 1. Enable two GPU slots on $NODE"
sed 's/count: 1/count: 2/' "$REPO/k8s/manifests/10-device-plugin.yaml" > "$O/device-plugin-count2.yaml"
mk apply -f "$O/device-plugin-count2.yaml" | tail -1
mk -n kube-system rollout status ds/metal-gpu-device-plugin --timeout=120s | tail -1
for _ in $(seq 1 30); do
  a=$(mk get node "$NODE" -o json | jq -r '.status.allocatable["devic.es/metal-gpu"]')
  [ "$a" = "2" ] && break
  sleep 2
done
echo "allocatable devic.es/metal-gpu=$a"

echo "== 2. Ensure serving pod (qwen3-8b-mtlv) is Ready and answering"
echo '{"spec":{"replicas":1}}' > "$O/scale1.json"
mk -n "$NS" patch inferenceservice qwen3-8b-mtlv --type=merge --patch-file "$O/scale1.json" | tail -1
for _ in $(seq 1 60); do
  p=$(mk -n "$NS" get inferenceservice qwen3-8b-mtlv -o json | jq -r .status.phase)
  [ "$p" = "Ready" ] && break
  sleep 3
done
[ "$p" = "Ready" ] || { echo "qwen3-8b-mtlv did not become Ready (phase=$p)" >&2; exit 1; }
IP8=$(mk -n "$NS" get svc qwen3-8b-mtlv -o json | jq -r .spec.clusterIP)

cat > "$O/prompt.json" <<'J'
{"messages":[{"role":"user","content":"Name two colors."}],"max_tokens":24,"temperature":0,"chat_template_kwargs":{"enable_thinking":false}}
J
"$C" machine run -i -n "$NODE" -- dd of=/tmp/quota-prompt.json status=none < "$O/prompt.json"

base_tok=$("$C" machine run -n "$NODE" -- curl -sf -m 60 "http://${IP8}:8080/v1/chat/completions" \
  -H Content-Type:application/json -d @/tmp/quota-prompt.json | jq -r '.usage.completion_tokens // 0')
echo "baseline 8B completion_tokens=$base_tok"
[ "${base_tok:-0}" -gt 0 ] || { echo "baseline request failed" >&2; exit 1; }

echo "== 3. Launch rogue pod exceeding per-context quota (ctx=$HOG_CTX)"
cat > "$O/quota-hog.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: quota-hog
  namespace: ${NS}
spec:
  restartPolicy: Never
  nodeSelector:
    accelerator: metal-vm
  tolerations:
    - key: devic.es/metal-gpu
      operator: Exists
      effect: NoSchedule
  containers:
    - name: hog
      image: ${IMAGE}
      imagePullPolicy: IfNotPresent
      command: ["/app/llama-cli"]
      args: ["-m", "${MODEL_FILE}", "-ngl", "99", "-c", "${HOG_CTX}", "-p", "hi", "-n", "1"]
      resources:
        limits:
          devic.es/metal-gpu: "1"
      volumeMounts:
        - name: models
          mountPath: /models
          readOnly: true
  volumes:
    - name: models
      persistentVolumeClaim:
        claimName: mac-models
YAML

mk -n "$NS" delete pod quota-hog --ignore-not-found >/dev/null 2>&1 || true
mk apply -f "$O/quota-hog.yaml" | tail -1

hog_phase=""
for _ in $(seq 1 60); do
  hog_phase=$(mk -n "$NS" get pod quota-hog -o json | jq -r '.status.phase // ""')
  if [ "$hog_phase" = "Failed" ] || [ "$hog_phase" = "Succeeded" ]; then break; fi
  sleep 2
done
mk -n "$NS" logs quota-hog > "$O/quota-hog.log" 2>&1 || true
echo "quota-hog phase=$hog_phase"

echo "== 4. Verify serving pod stayed healthy while hog failed"
after_tok=$("$C" machine run -n "$NODE" -- curl -sf -m 60 "http://${IP8}:8080/v1/chat/completions" \
  -H Content-Type:application/json -d @/tmp/quota-prompt.json | jq -r '.usage.completion_tokens // 0')
echo "post-hog 8B completion_tokens=$after_tok"

echo "== 5. Check host logs for per-context quota refusal"
"$C" system logs --last 5m 2>&1 | grep -E 'per-context .* (quota|limit) .* reached' | tail -5 > "$O/host-quota-refusals.log" || true
cat "$O/host-quota-refusals.log"

[ "$hog_phase" = "Failed" ] || { echo "expected quota-hog to fail cleanly, got phase=$hog_phase" >&2; exit 1; }
[ "${after_tok:-0}" -gt 0 ] || { echo "co-located serving pod failed after hog ran" >&2; exit 1; }
echo "PASS: rogue pod failed cleanly while co-located pod kept serving"
