# A Mac node in an existing cluster

A `container machine` with `--gpus` (the patched apple/container in [../../container](../../container))
joined to an existing microk8s cluster as a worker, LLMKube scheduling onto it like any other
node. Done on 2026-11-14: the M6 joined the home cluster (microk8s 1.35/1.36, Calico VXLAN, nine
Linux nodes, LLMKube 0.10.16), and a pod on another node called the Mac's Qwen3-8B service across
the overlay and got the right answer at 27.6 t/s generation.

## Networking: routed, through the Mac

apple/container gives a VM a NAT (vmnet shared) or host-only network; there is no bridged mode
(Virtualization.framework's bridged networking needs a restricted entitlement). So the LAN cannot
reach the node VM by itself, and a worker has to be reachable: the API server calls its kubelet
(10250/tcp), and every node sends it pod traffic (Calico VXLAN, 4789/udp).

What the Mac already does, measured from a cluster node with `tcpdump`:

- It forwards between its LAN interface and the VM bridge (`net.inet.ip.forwarding` is 1 while
  vmnet is up). With a route to the VM subnet via the Mac, a node reaches the VM, and the VM's
  replies leave with its own address (ping and TCP both work).
- Traffic the VM starts (its own VXLAN packets, its connections to the API server) leaves NATed to
  the Mac's LAN address.

So the cluster needs two changes, both reversible:

1. **A route to the VM subnet via the Mac on every other node.** [10-mac-node-routes.yaml](10-mac-node-routes.yaml)
   is a DaemonSet that adds it (and again after a reboot), skips the Mac node and any node that
   already routes that address, and removes the routes when deleted. Set `MAC_LAN_IP` and `VM_ROUTE`
   (the node VM's own address, as a /32) in it first, and give the Mac a DHCP reservation.
2. **Calico has to accept VXLAN from the Mac's address.** Calico drops overlay packets from
   addresses that aren't nodes ("Drop IPv4 VXLAN packets from non-allowed hosts"), and the Mac
   node's arrive NATed to the Mac's address. Felix's `externalNodesList` is the setting for that:

   ```sh
   kubectl patch felixconfigurations.crd.projectcalico.org default --type merge \
     -p '{"spec":{"externalNodesList":["<mac LAN IP>/32"]}}'
   ```

   It takes effect without a restart (the address appears in the `cali40all-vxlan-net` ipset).
   What it trusts: every VM on the Mac leaves NATed to that same address, so Calico accepts VXLAN from
   any of them, not only the node VM. Run nothing else on that Mac's container network that you
   would not let join the overlay.

The node registers with its VM address, and Calico's default autodetection (`can-reach=` a LAN
node) picks the same one, so nothing else in the cluster changes.

## Steps

```sh
# On the Mac: the node machine. 8 GB is plenty for the Qwen3 manifests (weights live outside the
# guest). Qwen4-35B-A3B at a 512K context (manifests/33) needs 30G and a 16 GiB region: create with
# --memory 30G, or run `container machine set --name macnode memory=30G gpu-shm=16` while the machine
# is stopped.
# `machine run` joins its arguments into one shell command line in the guest, so a quoted
# `sudo sh -c '... > file'` comes apart there, and the redirect runs outside sudo. Write files with
# `sudo dd of=...`, which needs no redirect inside the guest.
# --home-mount none: with the default (rw), anything privileged on this node (a DaemonSet that
# tolerates every taint, the device plugin) could read ~/.ssh and ~/.kube or edit ~/.zshrc and
# LaunchAgents. Files go in over `machine run -i` instead.
container machine create --gpus all --home-mount none --kernel /path/to/vmlinux-arm64-gpu-k8s \
  --cpus 8 --memory 8G --name macnode llmkube-mac-node:dev
container machine run -i -n macnode -- dd of=/tmp/setup-microk8s.sh status=none < k8s/node/setup-microk8s.sh
container machine run -n macnode -- sudo bash /tmp/setup-microk8s.sh
container machine run -i -n macnode -- sudo /snap/bin/microk8s ctr image import - < llmkube-llama-mtlv-dev.tar
# Models: copy them into the machine (the PV path in 20-models-pv.yaml is inside the VM)
container machine run -n macnode -- sudo mkdir -p /var/lib/mac-models
container machine run -i -n macnode -- sudo dd of=/var/lib/mac-models/Qwen3-8B-Q4_K_M.gguf bs=16M status=none \
  < poc/models/Qwen3-8B-Q4_K_M.gguf

# On the cluster
kubectl apply -f k8s/join/10-mac-node-routes.yaml          # after setting MAC_LAN_IP and VM_ROUTE (the node VM's /32)
kubectl patch felixconfigurations.crd.projectcalico.org default ...   # above

# The join token goes from a control-plane node straight into the machine, never through a file
container machine run -i -n macnode -- dd of=/tmp/join-worker.sh status=none < k8s/join/join-worker.sh
ssh <control-plane node> 'sudo microk8s add-node --token-ttl 900 --format short' \
  | grep -m1 '<control-plane IP>:25000' \
  | container machine run -i -n macnode -- sudo dd of=/root/.join status=none
container machine run -n macnode -- sudo chmod 600 /root/.join
container machine run -n macnode -- sudo bash /tmp/join-worker.sh /root/.join

# Label and taint right away: DaemonSets schedule onto the node in the seconds before
kubectl label node macnode accelerator=metal-vm
kubectl taint node macnode devic.es/metal-gpu=present:NoSchedule
kubectl get pods -A -o wide --field-selector spec.nodeName=macnode   # delete any that shouldn't be there

# Workloads: the device plugin, the models PV (hostPath on the Mac node), a Model and InferenceService.
# The namespace enforces Pod Security "baseline" (no privileged pods, no hostPath but the PV's).
kubectl apply -f k8s/manifests/00-namespace.yaml -f k8s/manifests/10-device-plugin.yaml \
  -f k8s/manifests/20-models-pv.yaml -f k8s/manifests/30-qwen3-8b.yaml   # with the models path set
```

## After a Mac reboot (IP change)

After the Mac reboots, vmnet can hand the container machine a different DHCP address (for example
`192.168.64.11` changing to `192.168.64.2`). The node comes back Ready and pods serve, but two
things still point at the old address:

1. **The kubelet serving certificate** (`/var/snap/microk8s/current/certs/kubelet.crt`) only lists
   the previous IP in its SANs, so `kubectl logs`, `exec` and `port-forward` fail with an x509
   error. Renew it in one command from the Mac:

   ```sh
   k8s/join/renew-kubelet-cert.sh macnode
   ```

   The script generates a CSR inside the VM (the private key never leaves the node), submits and
   approves a `kubernetes.io/kubelet-serving` CSR via `kubectl`, installs the signed cert and
   restarts `microk8s.daemon-kubelite`. It keeps every IP already in `kubelet.crt` alongside the
   new one (and any extra IPs passed on the command line), so if vmnet later hands back an earlier
   address the cert already covers it. Pass `--node <k8s-node>` if the Kubernetes Node name differs
   from the machine name.

2. **The routes DaemonSet** ([10-mac-node-routes.yaml](10-mac-node-routes.yaml)) pins the node's
   `/32` in `VM_ROUTE`. `renew-kubelet-cert.sh` checks it and prints the update command when it
   differs:

   ```sh
   kubectl -n kube-system set env ds/mac-node-routes VM_ROUTE=<new-node-vm-ip>/32
   ```

## What went wrong the first time

- Pods scheduled onto the node before it was labeled and tainted: an ingress controller, GPU
  operator feature discovery, and the routes DaemonSet itself. The routes DaemonSet's guard would
  have left the VM's own subnet route alone, and the DaemonSet controller removed its pod once the
  label was there; the other two were deleted by hand and stayed off because of the taint.
- No pod sandbox could start until the kubelet used `/etc/resolv.conf` (join-worker.sh does that now).
- With a stock apple/container also installed, launchd ran the stock services, and the first
  machine came up without a GPU (see [../../container](../../container)).

## Results

[../../docs/poc-results.md](../../docs/poc-results.md#a-mac-node-in-the-home-cluster-2026-11-14)
