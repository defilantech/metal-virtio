#!/bin/bash
# Inside the Mac node container machine, as root: install microk8s (the same distribution as the
# existing cluster), check the GPU, label and taint the node for Metal pods. PROTOTYPE.
# Standalone first; joining the existing cluster is a separate, explicit step (microk8s join --worker).
set -euo pipefail
CHANNEL=${CHANNEL:-1.36/stable}

ls -l /dev/dri/renderD128 || { echo "no /dev/dri/renderD128: machine needs --gpus and the GPU kernel" >&2; exit 1; }

snap wait system seed.loaded
snap list microk8s >/dev/null 2>&1 || snap install microk8s --classic --channel="$CHANNEL"
microk8s status --wait-ready --timeout 600 >/dev/null

NODE=$(microk8s kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
microk8s kubectl label node "$NODE" accelerator=metal-vm --overwrite
# As a worker in a shared cluster (TAINT=1), keep other workloads off the Mac node; LLMKube
# tolerates its GPU resource name automatically. Not standalone: the only node must run system pods.
if [ "${TAINT:-0}" = 1 ]; then
  microk8s kubectl taint node "$NODE" devic.es/metal-gpu=present:NoSchedule --overwrite
fi
microk8s kubectl get node "$NODE" -o wide
