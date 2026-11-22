# LLMKube POC plan: Metal inference in ordinary pods, no metal-agent

Goal: an LLMKube InferenceService runs as a normal pod on a Linux node VM on the Mac, and its
llama.cpp uses the host GPU through the virtio Metal device. No out-of-cluster metal-agent.

Status (2026-11-13): Step 1 was skipped. The node runs as an apple/container `container machine`
instead (Step 3's path), and LLMKube 0.10.17 serves from a pod on it unmodified: see
[../k8s](../k8s) and [poc-results.md](poc-results.md#llmkube-pod-on-a-mac-node). Step 2, joining
an existing cluster, is next.

## Why it should need no LLMKube code changes

LLMKube's AMD/Vulkan path already does everything except the image:

- It requests `devic.es/dri-render` from `squat/generic-device-plugin`, which injects
  `/dev/dri/renderD128` into the pod (`internal/controller/gpu_resources.go`,
  `vulkanDRIResourceName`).
- It adds the render group to the pod's `supplementalGroups` when that resource is scheduled
  (`internal/controller/deployment_builder.go`, around the `vulkan :=` check).
- `Model.spec.hardware.gpu.resourceName` can pin the resource explicitly, and
  `InferenceService.spec.image` / `nodeSelector` / `tolerations` choose image and node.

The virtio Metal device is also `/dev/dri/renderD128` inside the VM. The only new piece is an
image: `llama-server` built with `GGML_METAL=ON` on Linux plus `llama.cpp-mtlv.patch`.

## Step 1: local single-node cluster inside the GPU VM

Self-contained; touches no existing cluster.

1. Boot the VM (`scripts/run.sh --shm-gb 8 --mem-gb 16 --cpus 8`).
2. Install k3s (single node) in the guest.
3. Deploy `squat/generic-device-plugin` with the same `/dev/dri` render-node config used for the
   AMD path; confirm the node advertises `devic.es/dri-render`.
4. Build an arm64 `llama-server` image in the guest (podman/buildah, multi-stage: build llama.cpp
   with the mtlv patch, copy `llama-server` + shared libs). Import into k3s containerd
   (`k3s ctr images import`), `imagePullPolicy: IfNotPresent`.
5. Install the LLMKube operator (Helm chart from the llmkube repo).
6. Model with the Vulkan settings (or `gpu.resourceName: devic.es/dri-render`), InferenceService
   with `image:` set to the mtlv image. Model file: from the virtio-fs share or LLMKube's normal
   download path.
7. Proof: OpenAI-compatible request returns tokens; host log shows the context and GPU work;
   in-pod `llama-bench` matches the VM numbers in [poc-results.md](poc-results.md).

## Step 2: join the real cluster

Done 2026-11-14 with the M6 on the home LAN, without Tailscale: a route to the VM subnet via the
Mac on every other node, and Calico told to accept VXLAN from the Mac's address (the VM's own
outbound traffic is NATed to it). Same device plugin, image and manifests; LLMKube schedules onto
the Mac node with a nodeSelector. Networking findings and steps: [k8s/join](../k8s/join); results:
[poc-results.md](poc-results.md#a-mac-node-in-the-home-cluster-2026-11-14). A Mac that leaves the
LAN would still need Tailscale (or similar) instead of the route.

## Step 3: product path

Replace the standalone VZ host with apple/container: the device in a containerization fork (via
the `VZInstanceExtension` hook or a first-class `VMConfiguration` option), a guest kernel with
`CONFIG_DRM_VIRTIO_GPU=y`, and node VMs started by apple/container. See [design.md](design.md).

## Later LLMKube work (not needed for the POC)

- A first-class API, e.g. `accelerator: metal` with a mode for "in a VM node" vs "via metal-agent",
  selecting the mtlv image and resource.
- Long contexts: KV cache in GPU-only memory (see the poc-results "Issues found" section).
