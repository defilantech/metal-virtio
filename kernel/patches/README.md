# Upstream Linux Kernel & Virtio Standards Patches

`metal-virtio` requires **zero out-of-tree guest kernel patches**: any arm64 Linux kernel built with `CONFIG_DRM_VIRTIO_GPU=y` works out of the box using provisional capset ID `24`.

This directory holds upstream-targeted cleanup patches identified while building `metal-virtio`:

- **`0001-drm-virtio-use-64-bit-capset-mask.patch`**: Fixes `vgdev->capset_id_mask |= 1 << id` in `drivers/gpu/drm/virtio/virtgpu_kms.c` (32-bit shift into a `u64` mask) to `1ULL << id` with an `id < 64` guard. Target mailing list: `dri-devel@lists.freedesktop.org` / `virtualization@lists.linux.dev`.

## Virtio-GPU Capset Registration Notes

Once upstreamed with OASIS `virtio-comment` / `include/uapi/linux/virtio_gpu.h`, the provisional capset ID (`24`) can be assigned an official constant (e.g., `VIRTIO_GPU_CAPSET_METAL`) without changing the protocol v2 wire format ([`docs/protocol-spec.md`](../../docs/protocol-spec.md)).
