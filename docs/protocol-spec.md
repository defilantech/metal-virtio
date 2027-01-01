# Metal-over-Virtio-GPU Wire Protocol Specification (v2)

*Status: Draft Specification · Protocol Version 2 · Capset ID 24 (provisional)*

This document specifies the host-guest interface used by `metal-virtio` to expose Apple Silicon Metal compute to Linux virtual machines, OCI containers (`apple/container`), and Kubernetes pods over the stock Linux `virtio_gpu` DRM driver.

It is intended as a standalone reference so independent host hypervisors (`apple/container`, `mvgpu-host`, Lima, Tart, QEMU, `libkrun`) and guest runtimes (`libmtlcpp`, `libmtlv`, `metal-smi`, Kubernetes device plugins) can interoperate cleanly.

---

## 1. Virtio-GPU Device Identity & Configuration

A conformant host device exposes a render-only Virtio-GPU PCI device (`deviceID = 16`):

| Field | Value | Notes |
|---|---|---|
| Virtio Device ID | `16` | `VIRTIO_ID_GPU` |
| PCI Class / Subclass | `0x03` / `0x80` | Display controller / Other |
| Virtqueues | `2` | Queue 0: `controlq`; Queue 1: `cursorq` (drained and ignored) |
| Feature Bits (`subset0`) | `0x19` (`1<<0 \| 1<<3 \| 1<<4`) or `0x39` (with `1<<5`) | `VIRGL` (gates 3D/context/HOST3D), `RESOURCE_BLOB`, `CONTEXT_INIT`, optional `BLOB_ALIGNMENT` (Linux 7.2+) |
| Shared Memory Region | Region ID `1` (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE`) | Zero-copy PCI BAR aperture for guest-mappable `HOST3D` blobs (1, 2, 4, 8, or 16 GiB) |

### Device Configuration Space (`struct virtio_gpu_config`, little-endian)

```c
struct virtio_gpu_config {
    uint32_t events_read;    // 0
    uint32_t events_clear;   // 0
    uint32_t num_scanouts;   // 0 (render-only, no framebuffer)
    uint32_t num_capsets;    // 1
    uint32_t blob_alignment; // host page size in bytes (16384 on Apple Silicon); valid when bit 5 negotiated
};
```

Guest kernels prior to Linux 7.2 ignore feature bit 5 (`VIRTIO_GPU_F_BLOB_ALIGNMENT`) and read only the first 16 bytes; guest userspace MUST still round every `HOST3D` blob size to `caps.host_page_size` (16 KiB on Apple Silicon).

---

## 2. Control Queue Commands & Resource Semantics

All guest virtqueue elements MUST be copied out of guest memory once before parsing (TOCTOU rule).

| Command | Host Behavior |
|---|---|
| `GET_DISPLAY_INFO` (`0x0100`) | Returns 16 disabled `virtio_gpu_display_one` entries (`RESP_OK_DISPLAY_INFO`). |
| `GET_CAPSET_INFO` (`0x0108`) | For `capset_index == 0`: `capset_id = 24`, `max_version = 2`, `max_size = 320`. |
| `GET_CAPSET` (`0x0109`) | Returns the 320-byte `mtlv_caps` struct (`RESP_OK_CAPSET`). |
| `CTX_CREATE` (`0x0200`) | Validates `(context_init & 0xff) == 24`. Reusing a live `ctx_id` destroys the prior context first. Assigns a monotonically increasing 64-bit generation (`ctxGen`) so post-reset ID reuse cannot alias old blobs. |
| `CTX_DESTROY` (`0x0201`) | Drains queued command buffers, terminates the context's sandboxed executor process, signals any events waited on by in-flight work, and frees context state. |
| `RESOURCE_CREATE_BLOB` (`0x010c`) | Accepts `blob_mem == HOST3D` (`2`), `nr_entries == 0`, `size > 0`, `size % host_page_size == 0`. Allocates unlinked POSIX shared memory (`shm_open` + `shm_unlink`) bound to `(ctx_id, ctxGen)`. Mappable blobs (`flags & 1`) must satisfy `size <= shm_size`; non-mappable (GPU-only) blobs may scale up to `MTLDevice.maxBufferLength` within the VM/context/pod GPU memory budget and may be pinned with best-effort `mlock` on the host. |
| `RESOURCE_MAP_BLOB` (`0x0208`) | Maps a resource once into `VIRTIO_GPU_SHM_ID_HOST_VISIBLE` at a host-page-aligned offset with overflow-safe range check (`offset <= regionSize && size <= regionSize - offset`) and per-context/pod aperture quota enforcement (`RESP_ERR_OUT_OF_MEMORY` on overflow). Returns `VIRTIO_GPU_MAP_CACHE_CACHED` (`1`). |
| `RESOURCE_UNMAP_BLOB` (`0x0209`) | Waits for any in-flight map/unmap transition, then unmaps the exact mapped range and releases its aperture lease. |
| `RESOURCE_UNREF` (`0x0102`) | Removes the resource from the lookup table immediately and notifies the owning executor (`EXEC_MSG_BLOB_GONE`). Backing memory and its memory budget lease stay alive until unmapped and released by any in-flight GPU work. |
| `SUBMIT_3D` (`0x0207`) | Dispatches the command payload to the owning context. Fenced completions on any `(ctx_id, ring_idx)` MUST return to the guest strictly in submission order. |

---

## 3. Capset Payload (`mtlv_caps`, 320 bytes, little-endian)

```c
struct mtlv_caps {
    uint32_t magic;                            // 0x4D544C56 ('MTLV')
    uint32_t version;                          // 2
    uint64_t shm_size;                         // effective host-visible aperture (clamped by per-context cap)
    uint32_t host_page_size;                   // 16384 on Apple Silicon
    uint32_t max_buffer_bindings;              // 31
    char     name[128];                        // NUL-terminated MTLDevice.name
    uint64_t max_buffer_length;                // MTLDevice.maxBufferLength
    uint64_t recommended_max_working_set_size; // min(MTLDevice.recommendedMaxWorkingSetSize, effective memory budget)
    uint64_t max_threadgroup_memory_length;    // MTLDevice.maxThreadgroupMemoryLength
    uint32_t has_unified_memory;               // 1 on Apple Silicon
    uint32_t location;                         // MTLDeviceLocation
    uint32_t n_families;                       // <= 32
    int32_t  families[32];                     // supported MTLGPUFamily raw values
};
```

---

## 4. Context Rings & Record Framing

Guests initialize a context with `DRM_IOCTL_VIRTGPU_CONTEXT_INIT`:

- `VIRTGPU_CONTEXT_PARAM_CAPSET_ID = 24`
- `VIRTGPU_CONTEXT_PARAM_NUM_RINGS = 2`

Every `SUBMIT_3D` payload is a packed sequence of 4-byte-aligned little-endian records:

```c
struct mtlv_record_hdr {
    uint32_t op;  // enum mtlv_op
    uint32_t len; // total record size in bytes including this 8-byte header (4-byte aligned)
};
```

Two context rings are defined:

- **Ring 1 (`MTLV_RING_QUERY`)**: synchronous query/RPC ring. Each `SUBMIT_3D` carries one query record. The host writes the result into the context's registered reply blob before signaling the fence.
- **Ring 0 (`MTLV_RING_CMD`)**: asynchronous execution ring. Used for `mtlv` command buffers (`MTLV_OP_CB_BEGIN` ...), or for `metal-cpp` callback event delivery (`MTLV_OP_MSG_EVENTS = 10`).

A single DRM context latches to either the `mtlv` path or the `metal-cpp` path on its first path-specific operation; mixing both on the same `ctx_id` is rejected.

### Reply & Status Blob Layouts

```c
// Written at offset 0 of the registered reply blob (ring 1)
struct mtlv_reply {
    uint32_t seq;  // echoed query sequence number (written last)
    int32_t  err;  // 0 on success; nonzero: payload holds NUL-terminated UTF-8 error
    uint32_t len;  // payload byte count following this 16-byte header
    uint32_t pad;
};

// Written at slot = (cb_seq % 4096) * 64 of the registered status blob (ring 0, mtlv)
struct mtlv_status {
    uint32_t seq;     // echoed cb_seq (written last)
    int32_t  err;     // 0 on completion; nonzero on failure
    char     msg[56]; // NUL-terminated diagnostic on failure
};
```

---

## 5. Operation Codes

### Ring 1: Common & `mtlv` Queries

| Op | Name | Request Fields (after 8B header) | Reply Payload |
|---:|---|---|---|
| `1` | `MTLV_OP_SETUP` | `u32 seq, u32 reply_res, u32 status_res` | empty (`err = 0`) |
| `2` | `MTLV_OP_LIBRARY_NEW` | `u32 seq, u32 lib_id, u32 lang_ver, u32 n_macros, {str k, str v}*, str src` | empty (`err = 0`) or guest-safe compiler diagnostics |
| `3` | `MTLV_OP_LIBRARY_NAMES` | `u32 seq, u32 lib_id` | NUL-separated function names |
| `4` | `MTLV_OP_PIPELINE_NEW` | `u32 seq, u32 pipe_id, u32 lib_id, u32 n_consts, str name, {u32 idx, u32 type, u32 val}*` | `struct mtlv_pipeline_info` (16 B) |
| `5` | `MTLV_OP_EVENT_NEW` | `u32 seq, u32 event_id` | empty |
| `6` | `MTLV_OP_EVENT_QUERY` | `u32 seq, u32 event_id` | `u64 signaled_value` |
| `7` | `MTLV_OP_OBJECT_FREE` | `u32 seq, u32 obj_type (1=lib,2=pipe,3=event), u32 id` | empty |
| `8` | `MTLV_OP_MEMORY_INFO` | `u32 seq` | `u64 current_allocated_size, u64 recommended_working_set` |
| `9` | `MTLV_OP_MSG_BATCH` | `u32 seq, u8 batch[]` (see Section 6) | `u8 reply[]` (typed return value of last message) |
| `11` | `MTLV_OP_QUOTA_GRANT` | `u32 seq, u8 admin_key[32], u8 token[32], u64 max_bytes, u64 max_aperture, u32 max_blobs, u32 max_ctxs` | empty (admin: registers a per-pod `QuotaGroup`) |
| `12` | `MTLV_OP_QUOTA_REVOKE` | `u32 seq, u8 admin_key[32], u8 token[32]` | empty (admin: revokes a per-pod `QuotaGroup`) |
| `13` | `MTLV_OP_QUOTA_ATTACH` | `u32 seq, u8 token[32]` | `u64 max_bytes, u64 max_aperture` (attaches context to a pod `QuotaGroup`) |
| `14` | `MTLV_OP_LIBRARY_NEW_DATA` | `u32 seq, u32 lib_id, u32 data_len, u8 data[data_len]` (4-byte padded) | empty (`err = 0`) or guest-safe load error (executable `.metallib` only) |

When the host is started with a quota admin key (`--gpu-quota-admin-key`), contexts remain fail-closed until they complete `MTLV_OP_QUOTA_ATTACH` (unattached contexts are restricted to two bootstrap blobs for `MTLV_OP_SETUP` and `MTLV_OP_QUOTA_ATTACH` or admin grant/revoke calls).

Strings (`str`) are encoded as `u32 byte_len`, `byte_len` UTF-8 bytes, and `0..3` zero padding bytes to a 4-byte boundary.

### Ring 0: `mtlv` Command Buffer Stream

| Op | Name | Request Fields (after 8B header) |
|---:|---|---|
| `16` | `MTLV_OP_CB_BEGIN` | `u32 cb_seq, u32 status_slot` |
| `17` | `MTLV_OP_ENC_COMPUTE` | `u32 concurrent` (`0` serial, `1` concurrent) |
| `18` | `MTLV_OP_SET_PIPELINE` | `u32 pipe_id` |
| `19` | `MTLV_OP_SET_BUFFER` | `u32 index, u32 res_id, u64 offset` |
| `20` | `MTLV_OP_SET_BYTES` | `u32 index, u32 len, u8 bytes[len]` (4-byte padded) |
| `21` | `MTLV_OP_SET_TG_MEM` | `u32 index, u32 len` |
| `22` | `MTLV_OP_DISPATCH` | `u32 tg_x, tg_y, tg_z, tptg_x, tptg_y, tptg_z` |
| `23` | `MTLV_OP_BARRIER` | *(none; `MTLBarrierScopeBuffers`)* |
| `24` | `MTLV_OP_ENC_BLIT` | *(none)* |
| `25` | `MTLV_OP_BLIT_COPY` | `u32 src_res, u32 dst_res, u64 src_off, u64 dst_off, u64 size` |
| `26` | `MTLV_OP_BLIT_FILL` | `u32 res, u32 byte_val, u64 off, u64 len` |
| `27` | `MTLV_OP_ENC_END` | *(none)* |
| `28` | `MTLV_OP_EVENT_SIGNAL` | `u32 event_id, u32 pad, u64 value` |
| `29` | `MTLV_OP_EVENT_WAIT` | `u32 event_id, u32 pad, u64 value` |

### Ring 0: `metal-cpp` Async Callback Ring

| Op | Name | Request Fields | Reply (in `reply_res`) |
|---:|---|---|---|
| `10` | `MTLV_OP_MSG_EVENTS` | `u32 reply_res, u32 capacity` | `u32 count` followed by `count` records of `{u32 kind, u32 pad, u64 cookie, u64 arg0, u64 arg1}` |

Event kinds: `1` = command buffer scheduled, `2` = command buffer completed, `3` = `MTLSharedEvent` signaled.

---

## 6. `metal-cpp` Message Framing (`MTLV_OP_MSG_BATCH`)

An `MTLV_OP_MSG_BATCH` payload contains a `u32 message_count` followed by `message_count` little-endian messages (`poc/mtlcpp/runtime/mtlcpp_wire.h`):

```c
struct mtlcpp_msg_hdr {
    uint32_t kind;     // 0=OBJC, 1=FUNCTION, 2=FREE, 3=NEW_STRING, 4=NEW_DATA, 5=NEW_ARRAY,
                       // 6=NEW_DICT, 7=BLOB_BUFFER, 8=NEW_SET, 9=NEW_NUMBER
    uint32_t receiver; // guest handle ID (0 for classes / functions)
    uint32_t name;     // selector or function name table ID (0 for inline string)
    uint32_t result;   // guest handle ID to bind returned object to (0 if ignored)
    uint16_t flags;    // bit 0: has inline error_out handle
    uint16_t nargs;
};
```

Arguments are tagged by single-byte kind codes (`'q'` integer, `'d'` double, `'@'` object handle, `'Z'` inline byte blob, `'V'` raw struct value, `'^'` pointer-to-bytes, `'B'` completion/scheduled block cookie, `'E'` `NSError**` out-handle, `'L'` `MTLSharedEventListener` cookie).

Special `MTLCPP_MSG_FUNCTION` operations include `__mtlcpp_bufferWrite` and `__mtlcpp_bufferRead`, which stream CPU data between a reusable guest-mappable staging blob and a Tier-2 host-backed `MTLBuffer` outside the virtio-gpu PCI BAR (strictly validating handle type, non-private storage mode, blob ownership, and overflow-safe bounds).

---

## 7. Security & Isolation Invariants

A conformant host implementation MUST enforce:

1. **Per-context process isolation**: both `mtlv` and `metal-cpp` contexts execute inside dedicated, deny-by-default sandboxed host processes (`mvgpu-exec`) so a shader, argument buffer, or Metal assertion cannot read another context's GPU memory or terminate the hypervisor.
2. **Strict blob ownership**: a context may reference, map, or receive file descriptors only for blobs matching both its `ctx_id` and its `ctxGen`.
3. **Allowlist and argument type checking** (`metal-cpp`): only generated `(class/protocol, selector)` pairs run; object arguments and `NSArray` elements are checked against declared classes/protocols; CPU-side table indexes, ranges, threadgroup memory lengths, and argument-encoder offsets are validated before Metal sees them; methods exposing host files, processes, Mach ports, raw pointers, or raw `MTLResourceID`s are excluded.
4. **Macro and diagnostic hygiene** (`mtlv`): compile macros accept only ASCII identifier names and whitespace/quote/backslash-free values; compiler errors return only `program_source:` blocks.
5. **Resource caps and quotas**: bounded contexts, executor processes, blobs, VM/context/pod GPU memory budgets (counting both blobs and private executor GPU allocations), shared-memory aperture quotas, per-request size (`64 MiB`), in-flight and active command-buffer shaping caps, objects per context, and per-executor IPC write backlog.
