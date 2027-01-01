/*
 * mv_virtio.c - Linux DRM virtio-gpu transport for libmetal_virtio (Wire Protocol v2)
 */
#define _POSIX_C_SOURCE 200809L

#include "mv_internal.h"

#ifdef __linux__

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <drm/drm.h>
#include <drm/virtgpu_drm.h>

typedef struct mv_virtio_ctx {
    int               fd;
    mv_blob           reply;
    mv_blob           status;
    pthread_mutex_t   query_mu;
    uint32_t          query_seq;
    _Atomic uint64_t  next_blob_id;
} mv_virtio_ctx;

static int64_t virtgpu_getparam(int fd, uint64_t param) {
    int val = 0;
    struct drm_virtgpu_getparam gp;
    memset(&gp, 0, sizeof gp);
    gp.param = param;
    gp.value = (uintptr_t)&val;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_GETPARAM, &gp) != 0) {
        return -errno;
    }
    return (int64_t)val;
}

static mv_status virtio_blob_create(void* vctx, uint64_t aligned_size, bool mappable, mv_blob* out_blob) {
    mv_virtio_ctx* ctx = (mv_virtio_ctx*)vctx;
    memset(out_blob, 0, sizeof *out_blob);

    struct drm_virtgpu_resource_create_blob rc;
    memset(&rc, 0, sizeof rc);
    rc.blob_mem = VIRTGPU_BLOB_MEM_HOST3D;
    rc.blob_flags = mappable ? VIRTGPU_BLOB_FLAG_USE_MAPPABLE : VIRTGPU_BLOB_FLAG_USE_SHAREABLE;
    rc.size = aligned_size;
    rc.blob_id = atomic_fetch_add(&ctx->next_blob_id, 1u);

    if (ioctl(ctx->fd, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, &rc) != 0) {
        int e = errno;
        mv_status st = mv_status_from_errno(e);
        mv_set_error(st, "RESOURCE_CREATE_BLOB(%llu bytes, mappable=%d) failed: %s",
                     (unsigned long long)aligned_size, mappable ? 1 : 0, strerror(e));
        return st;
    }

    out_blob->bo = rc.bo_handle;
    out_blob->res = rc.res_handle;
    out_blob->size = aligned_size;
    out_blob->mapped = mappable;

    if (mappable) {
        struct drm_virtgpu_map m;
        memset(&m, 0, sizeof m);
        m.handle = out_blob->bo;
        if (ioctl(ctx->fd, DRM_IOCTL_VIRTGPU_MAP, &m) != 0) {
            int e = errno;
            struct drm_gem_close gc;
            memset(&gc, 0, sizeof gc);
            gc.handle = out_blob->bo;
            (void)ioctl(ctx->fd, DRM_IOCTL_GEM_CLOSE, &gc);
            memset(out_blob, 0, sizeof *out_blob);
            mv_status st = mv_status_from_errno(e);
            mv_set_error(st, "VIRTGPU_MAP failed: %s", strerror(e));
            return st;
        }
        void* p = mmap(NULL, (size_t)aligned_size, PROT_READ | PROT_WRITE, MAP_SHARED,
                       ctx->fd, (off_t)m.offset);
        if (p == MAP_FAILED) {
            int e = errno;
            struct drm_gem_close gc;
            memset(&gc, 0, sizeof gc);
            gc.handle = out_blob->bo;
            (void)ioctl(ctx->fd, DRM_IOCTL_GEM_CLOSE, &gc);
            memset(out_blob, 0, sizeof *out_blob);
            mv_status st = mv_status_from_errno(e);
            mv_set_error(st, "mmap(%llu bytes) failed: %s",
                         (unsigned long long)aligned_size, strerror(e));
            return st;
        }
        out_blob->map = p;
    }

    return MV_OK;
}

static void virtio_blob_destroy(void* vctx, mv_blob* blob) {
    mv_virtio_ctx* ctx = (mv_virtio_ctx*)vctx;
    if (!blob) return;
    if (blob->map) {
        munmap(blob->map, (size_t)blob->size);
    }
    if (blob->bo) {
        struct drm_gem_close gc;
        memset(&gc, 0, sizeof gc);
        gc.handle = blob->bo;
        (void)ioctl(ctx->fd, DRM_IOCTL_GEM_CLOSE, &gc);
    }
    memset(blob, 0, sizeof *blob);
}

static mv_status virtio_execbuf(int fd, const uint8_t* cmd, size_t len, uint32_t ring, int* out_fence) {
    if (len > UINT32_MAX) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "execbuf payload exceeds 32-bit size");
        return MV_ERR_INVALID_ARGUMENT;
    }
    struct drm_virtgpu_execbuffer eb;
    memset(&eb, 0, sizeof eb);
    eb.flags = VIRTGPU_EXECBUF_FENCE_FD_OUT | VIRTGPU_EXECBUF_RING_IDX;
    eb.size = (uint32_t)len;
    eb.command = (uintptr_t)cmd;
    eb.fence_fd = -1;
    eb.ring_idx = ring;

    while (ioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &eb) != 0) {
        if (errno == EINTR || errno == EAGAIN) continue;
        int e = errno;
        mv_status st = mv_status_from_errno(e);
        mv_set_error(st, "VIRTGPU_EXECBUFFER(ring=%u) failed: %s", ring, strerror(e));
        return st;
    }
    *out_fence = eb.fence_fd;
    return MV_OK;
}

static mv_status virtio_poll_fence(int fence_fd) {
    struct pollfd p = { fence_fd, POLLIN, 0 };
    while (poll(&p, 1, -1) < 0) {
        if (errno == EINTR) continue;
        int e = errno;
        close(fence_fd);
        mv_status st = mv_status_from_errno(e);
        mv_set_error(st, "poll(fence_fd) failed: %s", strerror(e));
        return st;
    }
    close(fence_fd);
    return MV_OK;
}

static mv_status virtio_query(void* vctx, const uint8_t* payload, size_t len,
                              uint8_t** out_data, size_t* out_len, int32_t* out_host_err) {
    mv_virtio_ctx* ctx = (mv_virtio_ctx*)vctx;
    if (len < 12u) {
        mv_set_error(MV_ERR_PROTOCOL, "query payload shorter than 12 bytes");
        return MV_ERR_PROTOCOL;
    }
    uint8_t* copy = (uint8_t*)malloc(len);
    if (!copy) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate query buffer");
        return MV_ERR_OUT_OF_MEMORY;
    }
    memcpy(copy, payload, len);

    pthread_mutex_lock(&ctx->query_mu);
    uint32_t seq = ++ctx->query_seq;
    copy[8]  = (uint8_t)(seq & 0xFFu);
    copy[9]  = (uint8_t)((seq >> 8) & 0xFFu);
    copy[10] = (uint8_t)((seq >> 16) & 0xFFu);
    copy[11] = (uint8_t)((seq >> 24) & 0xFFu);

    int fence_fd = -1;
    mv_status st = virtio_execbuf(ctx->fd, copy, len, MV_WIRE_RING_QUERY, &fence_fd);
    free(copy);
    if (st != MV_OK) {
        pthread_mutex_unlock(&ctx->query_mu);
        return st;
    }
    st = virtio_poll_fence(fence_fd);
    if (st != MV_OK) {
        pthread_mutex_unlock(&ctx->query_mu);
        return st;
    }

    mv_wire_reply hdr;
    memcpy(&hdr, ctx->reply.map, sizeof hdr);
    if (hdr.seq != seq) {
        pthread_mutex_unlock(&ctx->query_mu);
        mv_set_error(MV_ERR_PROTOCOL, "reply seq mismatch (%u != %u)", hdr.seq, seq);
        return MV_ERR_PROTOCOL;
    }

    size_t max_body = (size_t)ctx->reply.size - sizeof(mv_wire_reply);
    size_t body_len = hdr.len <= max_body ? (size_t)hdr.len : max_body;
    uint8_t* buf = NULL;
    if (out_data && body_len > 0) {
        buf = (uint8_t*)malloc(body_len + 1u);
        if (!buf) {
            pthread_mutex_unlock(&ctx->query_mu);
            mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to copy query reply");
            return MV_ERR_OUT_OF_MEMORY;
        }
        memcpy(buf, (const uint8_t*)ctx->reply.map + sizeof(mv_wire_reply), body_len);
        buf[body_len] = 0;
    }
    if (out_data) *out_data = buf;
    if (out_len) *out_len = body_len;
    if (out_host_err) *out_host_err = hdr.err;
    pthread_mutex_unlock(&ctx->query_mu);
    return MV_OK;
}

static mv_status virtio_submit_cb(void* vctx, const uint8_t* payload, size_t len,
                                  uint32_t cb_seq, uint32_t status_slot, int* out_fence_fd) {
    mv_virtio_ctx* ctx = (mv_virtio_ctx*)vctx;
    (void)cb_seq;
    (void)status_slot;
    return virtio_execbuf(ctx->fd, payload, len, MV_WIRE_RING_CMD, out_fence_fd);
}

static mv_status virtio_wait_fence(void* vctx, int fence_fd, uint32_t cb_seq, uint32_t status_slot,
                                   int32_t* out_err, char out_msg[56]) {
    mv_virtio_ctx* ctx = (mv_virtio_ctx*)vctx;
    mv_status st = virtio_poll_fence(fence_fd);
    if (st != MV_OK) return st;

    uint32_t idx = status_slot % MV_WIRE_STATUS_SLOTS;
    mv_wire_status slot_val;
    memcpy(&slot_val, (const uint8_t*)ctx->status.map + (size_t)idx * MV_WIRE_STATUS_SLOT_SZ,
           sizeof slot_val);
    if (slot_val.seq != cb_seq) {
        if (out_err) *out_err = -1;
        if (out_msg) snprintf(out_msg, 56, "status slot seq mismatch (%u != %u)", slot_val.seq, cb_seq);
        return MV_OK;
    }
    if (out_err) *out_err = slot_val.err;
    if (out_msg) {
        memcpy(out_msg, slot_val.msg, 55);
        out_msg[55] = '\0';
    }
    return MV_OK;
}

static void virtio_close(void* vctx) {
    mv_virtio_ctx* ctx = (mv_virtio_ctx*)vctx;
    if (!ctx) return;
    virtio_blob_destroy(ctx, &ctx->reply);
    virtio_blob_destroy(ctx, &ctx->status);
    if (ctx->fd >= 0) close(ctx->fd);
    pthread_mutex_destroy(&ctx->query_mu);
    free(ctx);
}

static const mv_transport_ops g_virtio_ops = {
    .blob_create     = virtio_blob_create,
    .blob_destroy    = virtio_blob_destroy,
    .query           = virtio_query,
    .submit_cb       = virtio_submit_cb,
    .wait_fence      = virtio_wait_fence,
    .close_transport = virtio_close,
};

mv_status mv_virtio_open(const mv_device_options* options,
                         mv_device_caps* out_caps,
                         const mv_transport_ops** out_ops,
                         void** out_ctx) {
    const char* node = (options && options->render_node && options->render_node[0])
                           ? options->render_node
                           : getenv("MTLV_RENDER_NODE");
    if (!node || !node[0]) node = "/dev/dri/renderD128";

    int fd = open(node, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        int e = errno;
        mv_status st = (e == ENOENT || e == ENODEV) ? MV_ERR_NO_DEVICE : mv_status_from_errno(e);
        mv_set_error(st, "cannot open %s: %s", node, strerror(e));
        return st;
    }

    int64_t has_ctx = virtgpu_getparam(fd, VIRTGPU_PARAM_CONTEXT_INIT);
    int64_t has_blob = virtgpu_getparam(fd, VIRTGPU_PARAM_RESOURCE_BLOB);
    if (has_ctx != 1 || has_blob != 1) {
        close(fd);
        mv_set_error(MV_ERR_UNSUPPORTED,
                     "%s lacks required virtio-gpu features (context_init=%lld resource_blob=%lld)",
                     node, (long long)has_ctx, (long long)has_blob);
        return MV_ERR_UNSUPPORTED;
    }

    mv_wire_caps raw_caps;
    memset(&raw_caps, 0, sizeof raw_caps);
    struct drm_virtgpu_get_caps gc;
    memset(&gc, 0, sizeof gc);
    gc.cap_set_id = MV_CAPSET_ID;
    gc.cap_set_ver = MV_PROTOCOL_VERSION;
    gc.addr = (uintptr_t)&raw_caps;
    gc.size = (uint32_t)sizeof raw_caps;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_GET_CAPS, &gc) != 0) {
        int e = errno;
        close(fd);
        mv_status st = mv_status_from_errno(e);
        mv_set_error(st, "VIRTGPU_GET_CAPS(capset=%u, v%u) failed: %s",
                     MV_CAPSET_ID, MV_PROTOCOL_VERSION, strerror(e));
        return st;
    }

    mv_status st = mv_decode_caps(&raw_caps, out_caps);
    if (st != MV_OK) {
        close(fd);
        return st;
    }

    struct drm_virtgpu_context_set_param params[2];
    memset(params, 0, sizeof params);
    params[0].param = VIRTGPU_CONTEXT_PARAM_CAPSET_ID;
    params[0].value = MV_CAPSET_ID;
    params[1].param = VIRTGPU_CONTEXT_PARAM_NUM_RINGS;
    params[1].value = 2;
    struct drm_virtgpu_context_init ci;
    memset(&ci, 0, sizeof ci);
    ci.num_params = 2;
    ci.ctx_set_params = (uintptr_t)params;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &ci) != 0) {
        int e = errno;
        close(fd);
        st = mv_status_from_errno(e);
        mv_set_error(st, "VIRTGPU_CONTEXT_INIT(capset=%u) failed: %s", MV_CAPSET_ID, strerror(e));
        return st;
    }

    mv_virtio_ctx* ctx = (mv_virtio_ctx*)calloc(1, sizeof *ctx);
    if (!ctx) {
        close(fd);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate virtio context");
        return MV_ERR_OUT_OF_MEMORY;
    }
    ctx->fd = fd;
    atomic_init(&ctx->next_blob_id, 1u);
    pthread_mutex_init(&ctx->query_mu, NULL);

    uint64_t page = out_caps->host_page_size;
    uint64_t reply_sz = 0, status_sz = 0;
    if (!mv_align_up_u64(MV_WIRE_REPLY_SIZE, page, &reply_sz) ||
        !mv_align_up_u64((uint64_t)MV_WIRE_STATUS_SLOTS * MV_WIRE_STATUS_SLOT_SZ, page, &status_sz)) {
        virtio_close(ctx);
        mv_set_error(MV_ERR_INTERNAL, "alignment overflow for bootstrap blobs");
        return MV_ERR_INTERNAL;
    }

    st = virtio_blob_create(ctx, reply_sz, true, &ctx->reply);
    if (st != MV_OK) {
        virtio_close(ctx);
        return st;
    }
    st = virtio_blob_create(ctx, status_sz, true, &ctx->status);
    if (st != MV_OK) {
        virtio_close(ctx);
        return st;
    }

    mv_stream s;
    mv_stream_init(&s);
    st = mv_encode_setup(&s, 0, ctx->reply.res, ctx->status.res);
    if (st == MV_OK) {
        int32_t host_err = 0;
        uint8_t* err_msg = NULL;
        size_t err_len = 0;
        st = virtio_query(ctx, s.data, s.len, &err_msg, &err_len, &host_err);
        if (st == MV_OK && host_err != 0) {
            mv_set_error(MV_ERR_PROTOCOL, "MTLV_OP_SETUP failed: %s",
                         (err_msg && err_len > 0) ? (const char*)err_msg : "host rejected setup");
            st = MV_ERR_PROTOCOL;
        }
        free(err_msg);
    }
    mv_stream_free(&s);
    if (st != MV_OK) {
        virtio_close(ctx);
        return st;
    }

    const char* tok_hex = (options && options->quota_token_hex && options->quota_token_hex[0])
                              ? options->quota_token_hex
                              : getenv("METAL_VIRTIO_QUOTA_TOKEN");
    if (tok_hex && tok_hex[0]) {
        uint8_t tok[32];
        if (!mv_parse_quota_token(tok_hex, tok)) {
            virtio_close(ctx);
            mv_set_error(MV_ERR_INVALID_ARGUMENT,
                         "invalid quota token (expected 64 non-zero hex characters)");
            return MV_ERR_INVALID_ARGUMENT;
        }
        mv_stream qs;
        mv_stream_init(&qs);
        st = mv_encode_quota_attach(&qs, 0, tok);
        if (st == MV_OK) {
            int32_t host_err = 0;
            uint8_t* reply_data = NULL;
            size_t reply_len = 0;
            st = virtio_query(ctx, qs.data, qs.len, &reply_data, &reply_len, &host_err);
            if (st == MV_OK && host_err != 0) {
                mv_set_error(MV_ERR_QUOTA, "MTLV_OP_QUOTA_ATTACH refused: %s",
                             (reply_data && reply_len > 0) ? (const char*)reply_data : "quota denied");
                st = MV_ERR_QUOTA;
            } else if (st == MV_OK && reply_len >= 16u) {
                uint64_t granted_mem = 0, granted_ap = 0;
                memcpy(&granted_mem, reply_data, 8u);
                memcpy(&granted_ap, reply_data + 8u, 8u);
                if (granted_mem > 0 && granted_mem < out_caps->recommended_max_working_set_size) {
                    out_caps->recommended_max_working_set_size = granted_mem;
                }
                if (granted_ap > 0 && granted_ap < out_caps->shm_size) {
                    out_caps->shm_size = granted_ap;
                }
            }
            free(reply_data);
        }
        mv_stream_free(&qs);
        if (st != MV_OK) {
            virtio_close(ctx);
            return st;
        }
    }

    *out_ops = &g_virtio_ops;
    *out_ctx = ctx;
    return MV_OK;
}

#else /* !__linux__ */

mv_status mv_virtio_open(const mv_device_options* options,
                         mv_device_caps* out_caps,
                         const mv_transport_ops** out_ops,
                         void** out_ctx) {
    (void)options;
    (void)out_caps;
    (void)out_ops;
    (void)out_ctx;
    mv_set_error(MV_ERR_UNSUPPORTED,
                 "virtio-gpu DRM transport is only available on Linux guest kernels");
    return MV_ERR_UNSUPPORTED;
}

#endif /* __linux__ */
