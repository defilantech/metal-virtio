# Guest kernels for container VMs

apple/containerization's `kernel/config-arm64` (tag 0.54.0, what container 1.7.1 pins), built against
Linux 6.18.5 (the source its `kernel/Makefile` uses), plus the options in a fragment. No patches.
Modules are off in that config, so every option is built in.

| Fragment | For | Options |
|---|---|---|
| `gpu.fragment` | `container run --gpus` | `DRM_VIRTIO_GPU` (`DRM` is already `y` in the cz config) |
| `k8s-node.fragment` | a container machine running a Kubernetes node | legacy iptables tables, the ipset types Calico uses |
| `16k.fragment` | 16 KiB guest pages (recommended under host memory pressure) | disables `ARM64_4K_PAGES`, enables `ARM64_16K_PAGES` |

Build on any arm64 Linux with a native toolchain (here: the spike VM, Debian 13, gcc 14.2):

```sh
curl -fsSLO https://raw.githubusercontent.com/apple/containerization/0.54.0/kernel/config-arm64
./build-gpu-kernel.sh config-arm64 out gpu gpu.fragment
./build-gpu-kernel.sh config-arm64 out gpu-16k gpu.fragment 16k.fragment
./build-gpu-kernel.sh config-arm64 out gpu-k8s gpu.fragment k8s-node.fragment
./build-gpu-kernel.sh config-arm64 out gpu-k8s-16k gpu.fragment k8s-node.fragment 16k.fragment
```

Output: `out/vmlinux-arm64-<name>` (pass it with `--kernel`) and the resolved `out/config-arm64-<name>`.
The script fails if any fragment option doesn't survive `olddefconfig`.

## Legacy iptables on 6.18

The cz config was written for 6.1 and sets `IP_NF_FILTER`, `IP_NF_NAT`, `IP_NF_MANGLE` and
`IP_NF_RAW`. In 6.18 those depend on `NETFILTER_XTABLES_LEGACY` (default `n`), which the config
doesn't set, so `olddefconfig` drops them when building 6.18.5. iptables over nftables still works
(`NFT_COMPAT=y`); anything that needs iptables-legacy doesn't. `k8s-node.fragment` adds them back.
