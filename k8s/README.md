# Kubernetes node on a Mac

LLMKube serving on the Mac GPU from an ordinary pod: a `container machine` with `--gpus` runs a
microk8s node, `squat/generic-device-plugin` advertises the render node, and an LLMKube
InferenceService runs the mtlv llama-server image. Works standalone (single-node microk8s in the
machine, LLMKube 0.10.17 unmodified). Next: join that node to an existing microk8s cluster as a
worker.

| Path | What | State |
|---|---|---|
| `image/` | arm64 llama-server/llama-bench with the mtlv backend (Debian trixie). `build.sh` stages the context and runs `container build`. Releases build and push it to ghcr.io from CI (`.github/workflows/release.yml`), tagged with the llama.cpp commit; a new package starts private, so the first push needs it made public in the org's package settings. | works: llama-bench in a `--gpus` container, see docs/poc-results.md |
| `node/Dockerfile` | Container machine image: Ubuntu 24.04, systemd, snapd. | works: boots with `/dev/dri/renderD128` (`root:render 0660`) |
| `node/setup-microk8s.sh` | Inside the machine: microk8s 1.36, label `accelerator=metal-vm`, optional taint. | works: node Ready (v1.36.2, containerd 2.2.3, kernel 6.18.5) |
| `device-plugin/` | Capacity-aware Go Kubernetes Device Plugin: probes `mtlv_caps` on `/dev/dri/renderD128`, advertises `metal-virtio.dev/gpu-memory-gib`, and optionally issues host-enforced per-pod `QuotaGroup` grants (`MTLV_OP_QUOTA_GRANT`). | unit-tested (`go test ./...`), `linux/arm64` static image |
| `manifests/` | Device plugins (`10-device-plugin.yaml` for `devic.es/metal-gpu`, `11-capacity-device-plugin.yaml` for `metal-virtio.dev/gpu-memory-gib`), hostPath PV over the Mac's model folder (a `pvc://` source, nothing downloaded), Qwen3-8B and Qwen3.8-27B Models + InferenceServices, a NodePort for load tests, and a multi-pod capacity example (`34-multi-pod-capacity-example.yaml`). | works: both serve, llama-bench in the pod at native speed |
| `bench/` | Benchmarks and tests: interleaved llama-bench, a concurrent load generator, correctness, sharing, limits, lifecycle. | see [bench/README.md](bench/README.md) |

The node uses its own resource name and label, not `devic.es/dri-render`, so AMD Vulkan pods and
Metal pods can't schedule onto each other's nodes in a mixed cluster. LLMKube needs no changes:
`accelerator: vulkan` takes its generic `/dev/dri` path, `gpu.resourceName` points it at the Mac's
resource (and becomes the toleration key), and `spec.image` swaps in the mtlv build.

## Steps so far

```sh
# kernel with GPU + Kubernetes netfilter options: see ../kernel
container build -t llmkube-mac-node:dev k8s/node
# --home-mount none: the default (rw) mounts your whole home into the VM, where anything privileged
# on the node could read ~/.ssh or edit ~/.zshrc. Files go in over `machine run -i` instead.
container machine create --gpus all --home-mount none --kernel /path/to/vmlinux-arm64-gpu-k8s \
  --cpus 8 --memory 16G --name macnode llmkube-mac-node:dev
container machine run -i -n macnode -- dd of=/tmp/setup-microk8s.sh status=none < k8s/node/setup-microk8s.sh
container machine run -n macnode -- sudo bash /tmp/setup-microk8s.sh

k8s/image/build.sh llmkube-llama-mtlv:dev
container image save --platform linux/arm64 -o k8s/out/llmkube-llama-mtlv-dev.tar llmkube-llama-mtlv:dev

# hostpath-storage gives the chart the default StorageClass it requires
container machine run -n macnode -- sudo /snap/bin/microk8s enable hostpath-storage
container machine run -i -n macnode -- sudo /snap/bin/microk8s ctr image import - < k8s/out/llmkube-llama-mtlv-dev.tar
container machine run -n macnode -- sudo /snap/bin/microk8s helm3 install llmkube /path/to/llmkube/charts/llmkube \
  -n llmkube-system --create-namespace --wait
container machine run -n macnode -- sudo /snap/bin/microk8s kubectl apply -f /path/to/k8s/manifests
```

`container machine run` re-splits its arguments, so quoted shell strings (`sh -c '...'`,
jsonpath with spaces) break; run one plain command at a time and parse `-o json` on the Mac.

## Result (2026-11-12, M5 Max)

- The node advertises `devic.es/metal-gpu: 1`; LLMKube schedules the pod there with
  `--n-gpu-layers 99 --ctx-size 8192` and limit `devic.es/metal-gpu: 1`. Model `Available`
  (`PVCModelReady`), InferenceService `Ready` in about 30 s.
- Chat request through the Service: correct answer, 143.5 t/s prompt and 89.5 t/s generation on a
  23-token prompt.
- Host log: `gpu: ctx 1 created capset=24 name=llama-server` from the machine's VM.
- `llama-bench -p 512 -n 128 -r 3` inside the pod (llama-server idle next to it), against native
  in the same minute:

| | pp512 | tg128 |
|---|---|---|
| LLMKube pod, run 1 | 2,772.2 ± 15.0 | 97.35 ± 0.40 |
| LLMKube pod, run 2 | 2,776.7 ± 21.7 | 97.08 ± 0.20 |
| native | 2,774.7 ± 3.5 | 97.77 ± 0.28 |

## Overnight results (2026-11-12)

Full tables in [docs/poc-results.md](../docs/poc-results.md#overnight-run-2026-11-12-quiet-machine).

- Qwen3.8-27B from an LLMKube pod: 17.7 GB loaded through the hostPath PV in about 10 s, Ready in
  about 25 s, 25.7 t/s generation in-pod (native 25.45). Under concurrent load the pod and native
  `llama-server` are indistinguishable (44.4 vs 44.1 aggregate t/s at 4 concurrent) and return the
  same greedy output.
- `test-backend-ops` in a `--gpus` container: identical to native (19,206 OK, 0 failed).
- Multiple pods can share one node's device. For capacity-aware scheduling and host-enforced
  per-pod quotas across multiple render-node FDs, deploy the capacity device plugin
  (`k8s/device-plugin/`, `k8s/manifests/11-capacity-device-plugin.yaml`) with `--gpu-quota-admin-key`
  on the container machine (see [docs/k8s-gpu-scheduling.md](../docs/k8s-gpu-scheduling.md)); it
  advertises `metal-virtio.dev/gpu-memory-gib` and works with unmodified LLMKube via
  `gpu.resourceName` + `gpu.count`. Without the capacity plugin, you can still set `count: 2` on
  `10-device-plugin.yaml` and bound individual contexts with `gpu-ctx-memory`, `gpu-ctx-aperture`,
  and `gpu-ctx-blobs` (checked by `k8s/bench/quotas.sh`), though per-context quotas alone do not
  stop a hostile pod from opening multiple FDs. Each context runs in its own sandboxed `mvgpu-exec`
  process with its own GPU address space. An inference pod needs little guest CPU or RAM because
  weights live in host memory outside the guest.
- Context up to 98304 fits the 8 GiB window for the 27B; 131072 fails cleanly at startup.

Operational notes:

- After a node machine restart the VM can come back on a new vmnet address; microk8s re-registers the
  node by itself, but anything pinned to the old address (a NodePort URL) breaks. A worker joined over
  Tailscale would use its stable tailnet address.
- After a restart, kubelet can re-admit a GPU pod before the device plugin registers; that pod fails
  with `UnexpectedAdmissionError` and its ReplicaSet replaces it. The Failed pod object stays until
  something deletes it, which matters on a microk8s datastore that already struggles with bloat.
- Size the InferenceService for the guest's real needs (the 27B at 6 CPU / 12Gi left no room for a
  second pod on an 8 CPU / 16 GB node; the 8B runs at full speed at 1 CPU / 3Gi).

## What LLMKube could add

None of this is needed for the POC; it would make the path first-class.

- An accelerator mode for "Metal in a VM node" (vs the metal-agent), so a Model doesn't borrow
  `accelerator: vulkan` and doesn't need `spec.image` and `gpu.resourceName` set by hand.
- A shipped, digest-pinned mtlv llama-server image, like the Vulkan and ROCm images.
- The render-group logic only fires for `devic.es/dri-render`; a non-root mtlv image on
  `devic.es/metal-gpu` would need `podSecurityContext.supplementalGroups` set per service.
- Default resource requests for this path sized for weights that live outside the guest.
- Garbage-collect inference pods that fail admission after a node restart.
