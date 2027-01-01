/*
 * mv_api.c - Public C11 API implementation for libmetal_virtio
 */
#define _POSIX_C_SOURCE 200809L

#include "mv_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* ---- Internal object structs ------------------------------------------------------------ */

typedef struct mv_ready_node {
    uint64_t              enqueue_seq;
    mv_command_buffer*    cb;
    struct mv_ready_node* next;
} mv_ready_node;

typedef struct mv_inflight_node {
    mv_command_buffer*       cb;
    struct mv_inflight_node* next;
} mv_inflight_node;

struct mv_device {
    mv_device_caps          caps;
    const mv_transport_ops* ops;
    void*                   transport_ctx;

    _Atomic uint32_t        next_obj_id;
    _Atomic uint64_t        guest_allocated;

    /* Ring 0 submission sequencing */
    pthread_mutex_t         ring0_mu;
    uint32_t                next_ring0_seq;

    /* Command buffer enqueue/commit ordering */
    pthread_mutex_t         submit_mu;
    uint64_t                next_enqueue;
    uint64_t                next_submit;
    mv_ready_node*          ready_head;

    /* Background completion thread for async ring-0 command buffers */
    pthread_mutex_t         comp_mu;
    pthread_cond_t          comp_cv;
    mv_inflight_node*       inflight_head;
    mv_inflight_node*       inflight_tail;
    bool                    closing;
    bool                    completer_started;
    pthread_t               completer_thread;

    /* Reusable Tier-1 staging ring for Tier-2 streaming write/read */
    pthread_mutex_t         staging_mu;
    uint32_t                staging_slot_count;
    uint64_t                staging_slot_bytes;
    uint32_t                staging_next;
    mv_staging_slot         staging[MV_STAGING_MAX_SLOTS];
};

struct mv_buffer {
    mv_device*     dev;
    mv_blob        blob;
    uint64_t       requested_length;
    mv_buffer_tier tier;
};

struct mv_library {
    mv_device*       dev;
    uint32_t         id;
    _Atomic uint32_t refcount;
};

struct mv_function {
    mv_library*           lib;
    char*                 name;
    mv_function_constant* constants;
    uint32_t              constant_count;
};

struct mv_pipeline {
    mv_device*       dev;
    uint32_t         id;
    mv_pipeline_info info;
};

struct mv_command_queue {
    mv_device* dev;
};

struct mv_command_buffer {
    mv_device*        dev;
    mv_stream         stream;
    uint64_t          enqueue_seq;
    uint32_t          ring0_seq;
    uint32_t          status_slot;
    int               fence_fd;
    _Atomic int       status;
    _Atomic uint32_t  refcount;
    pthread_mutex_t   mu;
    pthread_cond_t    cv;
    bool              done;
    char              error_msg[64];
};

struct mv_compute_encoder {
    mv_command_buffer* cb;
    bool               ended;
};

struct mv_blit_encoder {
    mv_command_buffer* cb;
    bool               ended;
};

struct mv_shared_event {
    mv_device* dev;
    uint32_t   id;
};

/* ---- Helpers ---------------------------------------------------------------------------- */

static char* mv_strdup_checked(const char* s) {
    size_t n = strlen(s);
    char* p = (char*)malloc(n + 1u);
    if (!p) return NULL;
    memcpy(p, s, n + 1u);
    return p;
}

static void store_le32_raw(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static void cb_retain(mv_command_buffer* cb) {
    atomic_fetch_add_explicit(&cb->refcount, 1u, memory_order_relaxed);
}

static void cb_release_internal(mv_command_buffer* cb) {
    if (!cb) return;
    if (atomic_fetch_sub_explicit(&cb->refcount, 1u, memory_order_acq_rel) == 1u) {
        mv_stream_free(&cb->stream);
        pthread_cond_destroy(&cb->cv);
        pthread_mutex_destroy(&cb->mu);
        free(cb);
    }
}

static void lib_retain(mv_library* lib) {
    atomic_fetch_add_explicit(&lib->refcount, 1u, memory_order_relaxed);
}

static mv_status device_query(mv_device* dev, const mv_stream* req,
                              uint8_t** out_data, size_t* out_len,
                              mv_status host_err_code) {
    int32_t host_err = 0;
    uint8_t* data = NULL;
    size_t len = 0;
    mv_status st = dev->ops->query(dev->transport_ctx, req->data, req->len,
                                   &data, &len, &host_err);
    if (st != MV_OK) {
        free(data);
        return st;
    }
    if (host_err != 0) {
        const char* msg = (data && len > 0) ? (const char*)data : mv_status_string(host_err_code);
        mv_set_error(host_err_code, "%s", msg);
        free(data);
        return host_err_code;
    }
    if (out_data) {
        *out_data = data;
    } else {
        free(data);
    }
    if (out_len) *out_len = len;
    return MV_OK;
}

static void device_free_object(mv_device* dev, uint32_t obj_type, uint32_t obj_id) {
    mv_stream s;
    mv_stream_init(&s);
    if (mv_encode_object_free(&s, 0, obj_type, obj_id) == MV_OK) {
        (void)device_query(dev, &s, NULL, NULL, MV_ERR_PROTOCOL);
    }
    mv_stream_free(&s);
}

static void lib_release_internal(mv_library* lib) {
    if (!lib) return;
    if (atomic_fetch_sub_explicit(&lib->refcount, 1u, memory_order_acq_rel) == 1u) {
        device_free_object(lib->dev, MV_OBJ_LIBRARY, lib->id);
        free(lib);
    }
}

/* ---- Background command-buffer completion thread ---------------------------------------- */

static void* completer_main(void* arg) {
    mv_device* dev = (mv_device*)arg;
    for (;;) {
        pthread_mutex_lock(&dev->comp_mu);
        while (!dev->inflight_head && !dev->closing) {
            pthread_cond_wait(&dev->comp_cv, &dev->comp_mu);
        }
        if (!dev->inflight_head && dev->closing) {
            pthread_mutex_unlock(&dev->comp_mu);
            break;
        }
        mv_inflight_node* node = dev->inflight_head;
        dev->inflight_head = node->next;
        if (!dev->inflight_head) dev->inflight_tail = NULL;
        pthread_mutex_unlock(&dev->comp_mu);

        mv_command_buffer* cb = node->cb;
        free(node);

        int32_t err = 0;
        char msg[56];
        memset(msg, 0, sizeof msg);
        mv_status wait_st = dev->ops->wait_fence(dev->transport_ctx, cb->fence_fd,
                                                 cb->ring0_seq, cb->status_slot, &err, msg);
        cb->fence_fd = -1;

        pthread_mutex_lock(&cb->mu);
        if (wait_st != MV_OK) {
            snprintf(cb->error_msg, sizeof cb->error_msg, "%s", mv_last_error());
            atomic_store_explicit(&cb->status, MV_CB_STATUS_ERROR, memory_order_release);
        } else if (err != 0) {
            snprintf(cb->error_msg, sizeof cb->error_msg, "%s", msg[0] ? msg : "command buffer error");
            atomic_store_explicit(&cb->status, MV_CB_STATUS_ERROR, memory_order_release);
        } else {
            atomic_store_explicit(&cb->status, MV_CB_STATUS_COMPLETED, memory_order_release);
        }
        cb->done = true;
        pthread_cond_broadcast(&cb->cv);
        pthread_mutex_unlock(&cb->mu);

        cb_release_internal(cb);
    }
    return NULL;
}

/* ---- Tier-2 staging ring helpers -------------------------------------------------------- */

static mv_status staging_wait_slot_locked(mv_device* dev, uint32_t idx) {
    mv_staging_slot* slot = &dev->staging[idx];
    if (!slot->in_flight) return MV_OK;

    int32_t err = 0;
    char msg[56];
    memset(msg, 0, sizeof msg);
    mv_status st = dev->ops->wait_fence(dev->transport_ctx, slot->fence_fd,
                                        slot->cb_seq, slot->status_slot, &err, msg);
    slot->in_flight = false;
    slot->fence_fd = -1;
    if (st != MV_OK) return st;
    if (err != 0) {
        mv_set_error(MV_ERR_EXECUTION, "Tier-2 staging blit failed: %s",
                     msg[0] ? msg : "host execution error");
        return MV_ERR_EXECUTION;
    }
    return MV_OK;
}

static mv_status staging_ensure_slot_locked(mv_device* dev, uint32_t idx) {
    mv_staging_slot* slot = &dev->staging[idx];
    if (slot->blob.map != NULL) return MV_OK;

    mv_status st = dev->ops->blob_create(dev->transport_ctx, dev->staging_slot_bytes,
                                         true, &slot->blob);
    if (st != MV_OK) return st;
    slot->in_flight = false;
    slot->fence_fd = -1;
    atomic_fetch_add_explicit(&dev->guest_allocated, slot->blob.size, memory_order_relaxed);
    return MV_OK;
}

static mv_status staging_submit_blit_locked(mv_device* dev, uint32_t slot_idx,
                                            uint32_t src_res, uint64_t src_off,
                                            uint32_t dst_res, uint64_t dst_off,
                                            uint64_t copy_size) {
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_cb_begin(&s, 0, 0);
    if (st == MV_OK) st = mv_encode_enc_blit(&s);
    if (st == MV_OK) st = mv_encode_blit_copy(&s, src_res, dst_res, src_off, dst_off, copy_size);
    if (st == MV_OK) st = mv_encode_enc_end(&s);
    if (st != MV_OK) {
        mv_stream_free(&s);
        return st;
    }

    pthread_mutex_lock(&dev->ring0_mu);
    uint32_t cb_seq = ++dev->next_ring0_seq;
    uint32_t status_slot = cb_seq % MV_WIRE_STATUS_SLOTS;
    store_le32_raw(s.data + 8u, cb_seq);
    store_le32_raw(s.data + 12u, status_slot);

    int fence_fd = -1;
    st = dev->ops->submit_cb(dev->transport_ctx, s.data, s.len, cb_seq, status_slot, &fence_fd);
    pthread_mutex_unlock(&dev->ring0_mu);
    mv_stream_free(&s);
    if (st != MV_OK) return st;

    mv_staging_slot* slot = &dev->staging[slot_idx];
    slot->in_flight = true;
    slot->fence_fd = fence_fd;
    slot->cb_seq = cb_seq;
    slot->status_slot = status_slot;
    return MV_OK;
}

/* ---- Device lifecycle & capabilities ---------------------------------------------------- */

mv_status mv_device_open_with_transport(const mv_device_caps* caps,
                                        const mv_transport_ops* ops,
                                        void* transport_ctx,
                                        uint32_t staging_slot_count,
                                        uint64_t staging_slot_bytes,
                                        mv_device** out_device) {
    if (!caps || !ops || !out_device) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null argument to device open");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_device = NULL;

    mv_device* dev = (mv_device*)calloc(1, sizeof *dev);
    if (!dev) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_device");
        return MV_ERR_OUT_OF_MEMORY;
    }

    dev->caps = *caps;
    dev->ops = ops;
    dev->transport_ctx = transport_ctx;
    atomic_init(&dev->next_obj_id, 1u);
    atomic_init(&dev->guest_allocated, 0u);

    uint32_t slots = staging_slot_count ? staging_slot_count : MV_STAGING_MAX_SLOTS;
    if (slots > MV_STAGING_MAX_SLOTS) slots = MV_STAGING_MAX_SLOTS;
    dev->staging_slot_count = slots;
    dev->staging_slot_bytes = mv_compute_staging_slot_size(
        staging_slot_bytes, dev->caps.shm_size, dev->caps.host_page_size);

    pthread_mutex_init(&dev->ring0_mu, NULL);
    pthread_mutex_init(&dev->submit_mu, NULL);
    pthread_mutex_init(&dev->comp_mu, NULL);
    pthread_cond_init(&dev->comp_cv, NULL);
    pthread_mutex_init(&dev->staging_mu, NULL);

    if (pthread_create(&dev->completer_thread, NULL, completer_main, dev) != 0) {
        pthread_mutex_destroy(&dev->staging_mu);
        pthread_cond_destroy(&dev->comp_cv);
        pthread_mutex_destroy(&dev->comp_mu);
        pthread_mutex_destroy(&dev->submit_mu);
        pthread_mutex_destroy(&dev->ring0_mu);
        free(dev);
        mv_set_error(MV_ERR_INTERNAL, "failed to spawn command buffer completion thread");
        return MV_ERR_INTERNAL;
    }
    dev->completer_started = true;

    *out_device = dev;
    return MV_OK;
}

mv_status mv_device_open(const mv_device_options* options, mv_device** out_device) {
    mv_clear_error();
    if (!out_device) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "out_device is NULL");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_device = NULL;

    if (options && options->struct_size != 0 && options->struct_size != sizeof(mv_device_options)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "invalid mv_device_options.struct_size");
        return MV_ERR_INVALID_ARGUMENT;
    }

    mv_device_caps caps;
    const mv_transport_ops* ops = NULL;
    void* tctx = NULL;
    mv_status st = mv_virtio_open(options, &caps, &ops, &tctx);
    if (st != MV_OK) return st;

    uint32_t slots = options ? options->staging_slot_count : 0u;
    uint64_t slot_bytes = options ? options->staging_slot_bytes : 0u;
    st = mv_device_open_with_transport(&caps, ops, tctx, slots, slot_bytes, out_device);
    if (st != MV_OK) {
        ops->close_transport(tctx);
    }
    return st;
}

void mv_device_close(mv_device* dev) {
    if (!dev) return;

    /* Stop completion thread and drain any in-flight command buffers. */
    if (dev->completer_started) {
        pthread_mutex_lock(&dev->comp_mu);
        dev->closing = true;
        pthread_cond_broadcast(&dev->comp_cv);
        pthread_mutex_unlock(&dev->comp_mu);
        pthread_join(dev->completer_thread, NULL);
    }

    /* Release any uncommitted/stranded ready nodes. */
    pthread_mutex_lock(&dev->submit_mu);
    mv_ready_node* r = dev->ready_head;
    dev->ready_head = NULL;
    pthread_mutex_unlock(&dev->submit_mu);
    while (r) {
        mv_ready_node* next = r->next;
        cb_release_internal(r->cb);
        free(r);
        r = next;
    }

    /* Drain and free Tier-2 staging ring blobs. */
    pthread_mutex_lock(&dev->staging_mu);
    for (uint32_t i = 0; i < dev->staging_slot_count; i++) {
        (void)staging_wait_slot_locked(dev, i);
        if (dev->staging[i].blob.bo || dev->staging[i].blob.map || dev->staging[i].blob.res) {
            uint64_t sz = dev->staging[i].blob.size;
            dev->ops->blob_destroy(dev->transport_ctx, &dev->staging[i].blob);
            atomic_fetch_sub_explicit(&dev->guest_allocated, sz, memory_order_relaxed);
        }
    }
    pthread_mutex_unlock(&dev->staging_mu);

    dev->ops->close_transport(dev->transport_ctx);

    pthread_mutex_destroy(&dev->staging_mu);
    pthread_cond_destroy(&dev->comp_cv);
    pthread_mutex_destroy(&dev->comp_mu);
    pthread_mutex_destroy(&dev->submit_mu);
    pthread_mutex_destroy(&dev->ring0_mu);
    free(dev);
}

mv_status mv_device_get_caps(const mv_device* dev, mv_device_caps* out_caps) {
    mv_clear_error();
    if (!dev || !out_caps) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_caps");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_caps = dev->caps;
    return MV_OK;
}

bool mv_device_supports_family(const mv_device* dev, int32_t family) {
    if (!dev) return false;
    for (uint32_t i = 0; i < dev->caps.n_families && i < MV_MAX_FAMILIES; i++) {
        if (dev->caps.families[i] == family) return true;
    }
    return false;
}

mv_status mv_device_query_memory_info(mv_device* dev, mv_memory_info* out_info) {
    mv_clear_error();
    if (!dev || !out_info) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_info");
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_memory_info(&s, 0);
    if (st == MV_OK) {
        uint8_t* data = NULL;
        size_t len = 0;
        st = device_query(dev, &s, &data, &len, MV_ERR_PROTOCOL);
        if (st == MV_OK) {
            if (len < 16u) {
                mv_set_error(MV_ERR_PROTOCOL, "short MEMORY_INFO reply (%zu bytes)", len);
                st = MV_ERR_PROTOCOL;
            } else {
                memcpy(&out_info->current_allocated_size, data, 8u);
                memcpy(&out_info->recommended_working_set_size, data + 8u, 8u);
            }
        }
        free(data);
    }
    mv_stream_free(&s);
    return st;
}

uint64_t mv_device_guest_allocated_bytes(const mv_device* dev) {
    if (!dev) return 0u;
    return atomic_load_explicit(&dev->guest_allocated, memory_order_relaxed);
}

/* ---- Tier-1 shared & Tier-2 host-backed buffers ----------------------------------------- */

mv_status mv_buffer_new(mv_device* dev, uint64_t length, mv_buffer_tier tier,
                        mv_buffer** out_buffer) {
    mv_clear_error();
    if (!dev || !out_buffer) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_buffer = NULL;
    if (length == 0) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "buffer length must be > 0");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (tier != MV_BUFFER_TIER1_SHARED && tier != MV_BUFFER_TIER2_PRIVATE) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "invalid buffer tier %d", (int)tier);
        return MV_ERR_INVALID_ARGUMENT;
    }

    uint64_t aligned = 0;
    if (!mv_align_up_u64(length, dev->caps.host_page_size, &aligned)) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "buffer size %llu overflows alignment",
                     (unsigned long long)length);
        return MV_ERR_OUT_OF_MEMORY;
    }

    bool mappable = (tier == MV_BUFFER_TIER1_SHARED);
    if (mappable && dev->caps.shm_size > 0 && aligned > dev->caps.shm_size) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY,
                     "Tier-1 shared buffer (%llu bytes) exceeds PCI BAR aperture (%llu bytes); use MV_BUFFER_TIER2_PRIVATE",
                     (unsigned long long)aligned, (unsigned long long)dev->caps.shm_size);
        return MV_ERR_OUT_OF_MEMORY;
    }
    if (dev->caps.max_buffer_length > 0 && aligned > dev->caps.max_buffer_length) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY,
                     "buffer size (%llu bytes) exceeds device max_buffer_length (%llu bytes)",
                     (unsigned long long)aligned, (unsigned long long)dev->caps.max_buffer_length);
        return MV_ERR_OUT_OF_MEMORY;
    }

    mv_buffer* buf = (mv_buffer*)calloc(1, sizeof *buf);
    if (!buf) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_buffer");
        return MV_ERR_OUT_OF_MEMORY;
    }

    mv_status st = dev->ops->blob_create(dev->transport_ctx, aligned, mappable, &buf->blob);
    if (st != MV_OK) {
        free(buf);
        return st;
    }

    buf->dev = dev;
    buf->requested_length = length;
    buf->tier = tier;
    atomic_fetch_add_explicit(&dev->guest_allocated, buf->blob.size, memory_order_relaxed);
    *out_buffer = buf;
    return MV_OK;
}

void mv_buffer_release(mv_buffer* buf) {
    if (!buf) return;
    uint64_t sz = buf->blob.size;
    buf->dev->ops->blob_destroy(buf->dev->transport_ctx, &buf->blob);
    atomic_fetch_sub_explicit(&buf->dev->guest_allocated, sz, memory_order_relaxed);
    free(buf);
}

void* mv_buffer_contents(const mv_buffer* buf) {
    return buf ? buf->blob.map : NULL;
}

uint64_t mv_buffer_length(const mv_buffer* buf) {
    return buf ? buf->requested_length : 0u;
}

uint64_t mv_buffer_aligned_size(const mv_buffer* buf) {
    return buf ? buf->blob.size : 0u;
}

mv_buffer_tier mv_buffer_tier_of(const mv_buffer* buf) {
    return buf ? buf->tier : MV_BUFFER_TIER1_SHARED;
}

uint32_t mv_buffer_resource_id(const mv_buffer* buf) {
    return buf ? buf->blob.res : 0u;
}

mv_status mv_buffer_write(mv_buffer* buf, uint64_t dst_offset, const void* src, uint64_t length) {
    mv_clear_error();
    if (!buf || (length > 0 && !src)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null buffer or source pointer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (!mv_range_fits(dst_offset, length, buf->requested_length)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT,
                     "buffer write [%llu, +%llu) out of range (length=%llu)",
                     (unsigned long long)dst_offset, (unsigned long long)length,
                     (unsigned long long)buf->requested_length);
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (length == 0) return MV_OK;

    /* Tier-1 shared buffer: direct zero-copy BAR write */
    if (buf->tier == MV_BUFFER_TIER1_SHARED && buf->blob.map) {
        memcpy((uint8_t*)buf->blob.map + dst_offset, src, (size_t)length);
        return MV_OK;
    }

    /* Tier-2 host-backed buffer: chunked streaming through the reusable staging ring */
    mv_device* dev = buf->dev;
    pthread_mutex_lock(&dev->staging_mu);

    const uint8_t* p = (const uint8_t*)src;
    uint64_t remaining = length;
    uint64_t cur_off = dst_offset;
    mv_status st = MV_OK;

    while (remaining > 0) {
        uint32_t idx = dev->staging_next;
        dev->staging_next = (dev->staging_next + 1u) % dev->staging_slot_count;

        st = staging_wait_slot_locked(dev, idx);
        if (st != MV_OK) break;
        st = staging_ensure_slot_locked(dev, idx);
        if (st != MV_OK) break;

        uint64_t chunk = mv_tier2_plan_chunk(remaining, dev->staging_slot_bytes);
        memcpy(dev->staging[idx].blob.map, p, (size_t)chunk);

        st = staging_submit_blit_locked(dev, idx,
                                        dev->staging[idx].blob.res, 0u,
                                        buf->blob.res, cur_off, chunk);
        if (st != MV_OK) break;

        p += chunk;
        cur_off += chunk;
        remaining -= chunk;
    }

    /* Drain all in-flight staging slots so the caller can reuse src and issue GPU work immediately. */
    for (uint32_t i = 0; i < dev->staging_slot_count; i++) {
        mv_status wst = staging_wait_slot_locked(dev, i);
        if (st == MV_OK && wst != MV_OK) st = wst;
    }

    pthread_mutex_unlock(&dev->staging_mu);
    return st;
}

mv_status mv_buffer_read(mv_buffer* buf, uint64_t src_offset, void* dst, uint64_t length) {
    mv_clear_error();
    if (!buf || (length > 0 && !dst)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null buffer or destination pointer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (!mv_range_fits(src_offset, length, buf->requested_length)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT,
                     "buffer read [%llu, +%llu) out of range (length=%llu)",
                     (unsigned long long)src_offset, (unsigned long long)length,
                     (unsigned long long)buf->requested_length);
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (length == 0) return MV_OK;

    /* Tier-1 shared buffer: direct zero-copy BAR read */
    if (buf->tier == MV_BUFFER_TIER1_SHARED && buf->blob.map) {
        memcpy(dst, (const uint8_t*)buf->blob.map + src_offset, (size_t)length);
        return MV_OK;
    }

    /* Tier-2 host-backed buffer: chunked readback via staging ring */
    mv_device* dev = buf->dev;
    pthread_mutex_lock(&dev->staging_mu);

    uint8_t* out = (uint8_t*)dst;
    uint64_t remaining = length;
    uint64_t cur_off = src_offset;
    mv_status st = MV_OK;

    while (remaining > 0) {
        uint32_t idx = dev->staging_next;
        dev->staging_next = (dev->staging_next + 1u) % dev->staging_slot_count;

        st = staging_wait_slot_locked(dev, idx);
        if (st != MV_OK) break;
        st = staging_ensure_slot_locked(dev, idx);
        if (st != MV_OK) break;

        uint64_t chunk = mv_tier2_plan_chunk(remaining, dev->staging_slot_bytes);
        st = staging_submit_blit_locked(dev, idx,
                                        buf->blob.res, cur_off,
                                        dev->staging[idx].blob.res, 0u, chunk);
        if (st != MV_OK) break;

        st = staging_wait_slot_locked(dev, idx);
        if (st != MV_OK) break;

        memcpy(out, dev->staging[idx].blob.map, (size_t)chunk);
        out += chunk;
        cur_off += chunk;
        remaining -= chunk;
    }

    pthread_mutex_unlock(&dev->staging_mu);
    return st;
}

/* ---- Libraries, functions & compute pipelines ------------------------------------------- */

mv_status mv_library_new_with_data(mv_device* dev, const void* data, size_t length,
                                   mv_library** out_library) {
    mv_clear_error();
    if (!dev || !out_library) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_library");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_library = NULL;

    uint32_t lib_id = atomic_fetch_add_explicit(&dev->next_obj_id, 1u, memory_order_relaxed);
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_library_new_data(&s, 0, lib_id, data, length);
    if (st == MV_OK) {
        st = device_query(dev, &s, NULL, NULL, MV_ERR_COMPILE);
    }
    mv_stream_free(&s);
    if (st != MV_OK) return st;

    mv_library* lib = (mv_library*)calloc(1, sizeof *lib);
    if (!lib) {
        device_free_object(dev, MV_OBJ_LIBRARY, lib_id);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_library");
        return MV_ERR_OUT_OF_MEMORY;
    }
    lib->dev = dev;
    lib->id = lib_id;
    atomic_init(&lib->refcount, 1u);
    *out_library = lib;
    return MV_OK;
}

mv_status mv_library_new_with_source(mv_device* dev, const char* source, size_t length,
                                     const mv_compile_options* options,
                                     mv_library** out_library) {
    mv_clear_error();
    if (!dev || !out_library) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_library");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_library = NULL;

    uint32_t lib_id = atomic_fetch_add_explicit(&dev->next_obj_id, 1u, memory_order_relaxed);
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_library_new_source(&s, 0, lib_id, source, length, options);
    if (st == MV_OK) {
        st = device_query(dev, &s, NULL, NULL, MV_ERR_COMPILE);
    }
    mv_stream_free(&s);
    if (st != MV_OK) return st;

    mv_library* lib = (mv_library*)calloc(1, sizeof *lib);
    if (!lib) {
        device_free_object(dev, MV_OBJ_LIBRARY, lib_id);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_library");
        return MV_ERR_OUT_OF_MEMORY;
    }
    lib->dev = dev;
    lib->id = lib_id;
    atomic_init(&lib->refcount, 1u);
    *out_library = lib;
    return MV_OK;
}

mv_status mv_library_get_function_names(mv_library* lib, char* out_buf, size_t buf_cap,
                                        size_t* out_len) {
    mv_clear_error();
    if (!lib || !out_len) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null library or out_len");
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_library_names(&s, 0, lib->id);
    if (st == MV_OK) {
        uint8_t* data = NULL;
        size_t len = 0;
        st = device_query(lib->dev, &s, &data, &len, MV_ERR_NOT_FOUND);
        if (st == MV_OK) {
            *out_len = len;
            if (out_buf) {
                size_t copy = len < buf_cap ? len : buf_cap;
                if (copy > 0 && data) memcpy(out_buf, data, copy);
                if (buf_cap < len) {
                    mv_set_error(MV_ERR_INVALID_ARGUMENT,
                                 "buffer too small for function names (%zu < %zu)", buf_cap, len);
                    st = MV_ERR_INVALID_ARGUMENT;
                }
            }
        }
        free(data);
    }
    mv_stream_free(&s);
    return st;
}

void mv_library_release(mv_library* lib) {
    lib_release_internal(lib);
}

mv_status mv_function_new(mv_library* lib, const char* name,
                          const mv_function_constant* constants, uint32_t constant_count,
                          mv_function** out_function) {
    mv_clear_error();
    if (!lib || !name || !name[0] || !out_function) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null library, empty name, or null out_function");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_function = NULL;
    if (constant_count > 0 && !constants) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "constant_count > 0 with NULL constants");
        return MV_ERR_INVALID_ARGUMENT;
    }
    for (uint32_t i = 0; i < constant_count; i++) {
        if (constants[i].index >= MV_MAX_CONST_INDEX) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "function constant index %u >= %u",
                         constants[i].index, MV_MAX_CONST_INDEX);
            return MV_ERR_INVALID_ARGUMENT;
        }
        if (constants[i].type != MV_CONST_SHORT && constants[i].type != MV_CONST_INT &&
            constants[i].type != MV_CONST_BOOL) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "invalid function constant type %d",
                         (int)constants[i].type);
            return MV_ERR_INVALID_ARGUMENT;
        }
    }

    mv_function* fn = (mv_function*)calloc(1, sizeof *fn);
    if (!fn) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_function");
        return MV_ERR_OUT_OF_MEMORY;
    }
    fn->name = mv_strdup_checked(name);
    if (!fn->name) {
        free(fn);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to copy function name");
        return MV_ERR_OUT_OF_MEMORY;
    }
    if (constant_count > 0) {
        fn->constants = (mv_function_constant*)malloc((size_t)constant_count * sizeof(*constants));
        if (!fn->constants) {
            free(fn->name);
            free(fn);
            mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to copy function constants");
            return MV_ERR_OUT_OF_MEMORY;
        }
        memcpy(fn->constants, constants, (size_t)constant_count * sizeof(*constants));
        fn->constant_count = constant_count;
    }
    lib_retain(lib);
    fn->lib = lib;
    *out_function = fn;
    return MV_OK;
}

const char* mv_function_name(const mv_function* fn) {
    return fn ? fn->name : NULL;
}

void mv_function_release(mv_function* fn) {
    if (!fn) return;
    lib_release_internal(fn->lib);
    free(fn->constants);
    free(fn->name);
    free(fn);
}

mv_status mv_pipeline_new(mv_device* dev, const mv_function* fn, mv_pipeline** out_pipeline) {
    mv_clear_error();
    if (!dev || !fn || !out_pipeline) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device, function, or out_pipeline");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_pipeline = NULL;
    if (fn->lib->dev != dev) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "function does not belong to this device");
        return MV_ERR_INVALID_ARGUMENT;
    }

    uint32_t pipe_id = atomic_fetch_add_explicit(&dev->next_obj_id, 1u, memory_order_relaxed);
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_pipeline_new(&s, 0, pipe_id, fn->lib->id, fn->name,
                                          fn->constants, fn->constant_count);
    uint8_t* data = NULL;
    size_t len = 0;
    if (st == MV_OK) {
        st = device_query(dev, &s, &data, &len, MV_ERR_COMPILE);
    }
    mv_stream_free(&s);
    if (st != MV_OK) {
        free(data);
        return st;
    }
    if (!data || len < sizeof(mv_wire_pipeline_info)) {
        free(data);
        device_free_object(dev, MV_OBJ_PIPELINE, pipe_id);
        mv_set_error(MV_ERR_PROTOCOL, "short PIPELINE_NEW reply (%zu bytes)", len);
        return MV_ERR_PROTOCOL;
    }

    mv_wire_pipeline_info wire_info;
    memcpy(&wire_info, data, sizeof wire_info);
    free(data);

    mv_pipeline* pipe = (mv_pipeline*)calloc(1, sizeof *pipe);
    if (!pipe) {
        device_free_object(dev, MV_OBJ_PIPELINE, pipe_id);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_pipeline");
        return MV_ERR_OUT_OF_MEMORY;
    }
    pipe->dev = dev;
    pipe->id = pipe_id;
    pipe->info.max_total_threads_per_threadgroup = wire_info.max_total_threads_per_threadgroup;
    pipe->info.thread_execution_width = wire_info.thread_execution_width;
    pipe->info.static_threadgroup_memory_length = wire_info.static_threadgroup_memory_length;
    *out_pipeline = pipe;
    return MV_OK;
}

mv_status mv_pipeline_get_info(const mv_pipeline* pipe, mv_pipeline_info* out_info) {
    mv_clear_error();
    if (!pipe || !out_info) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null pipeline or out_info");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_info = pipe->info;
    return MV_OK;
}

void mv_pipeline_release(mv_pipeline* pipe) {
    if (!pipe) return;
    device_free_object(pipe->dev, MV_OBJ_PIPELINE, pipe->id);
    free(pipe);
}

/* ---- Command queues, command buffers & encoders ----------------------------------------- */

mv_status mv_command_queue_new(mv_device* dev, mv_command_queue** out_queue) {
    mv_clear_error();
    if (!dev || !out_queue) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_queue");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_queue = NULL;
    mv_command_queue* q = (mv_command_queue*)calloc(1, sizeof *q);
    if (!q) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_command_queue");
        return MV_ERR_OUT_OF_MEMORY;
    }
    q->dev = dev;
    *out_queue = q;
    return MV_OK;
}

void mv_command_queue_release(mv_command_queue* q) {
    free(q);
}

mv_status mv_command_buffer_new(mv_command_queue* q, mv_command_buffer** out_cb) {
    mv_clear_error();
    if (!q || !out_cb) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null queue or out_cb");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_cb = NULL;
    mv_command_buffer* cb = (mv_command_buffer*)calloc(1, sizeof *cb);
    if (!cb) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_command_buffer");
        return MV_ERR_OUT_OF_MEMORY;
    }
    cb->dev = q->dev;
    cb->enqueue_seq = UINT64_MAX;
    cb->fence_fd = -1;
    atomic_init(&cb->status, MV_CB_STATUS_NOT_ENQUEUED);
    atomic_init(&cb->refcount, 1u);
    pthread_mutex_init(&cb->mu, NULL);
    pthread_cond_init(&cb->cv, NULL);
    mv_stream_init(&cb->stream);

    mv_status st = mv_encode_cb_begin(&cb->stream, 0, 0);
    if (st != MV_OK) {
        cb_release_internal(cb);
        return st;
    }
    *out_cb = cb;
    return MV_OK;
}

mv_status mv_command_buffer_enqueue(mv_command_buffer* cb) {
    mv_clear_error();
    if (!cb) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    pthread_mutex_lock(&cb->dev->submit_mu);
    if (cb->enqueue_seq == UINT64_MAX) {
        cb->enqueue_seq = cb->dev->next_enqueue++;
        atomic_store_explicit(&cb->status, MV_CB_STATUS_ENQUEUED, memory_order_release);
    }
    pthread_mutex_unlock(&cb->dev->submit_mu);
    return MV_OK;
}

static mv_status flush_ready_locked(mv_device* dev) {
    mv_status first_err = MV_OK;
    while (dev->ready_head && dev->ready_head->enqueue_seq == dev->next_submit) {
        mv_ready_node* r = dev->ready_head;
        dev->ready_head = r->next;
        dev->next_submit++;

        mv_command_buffer* cb = r->cb;
        free(r);

        pthread_mutex_lock(&dev->ring0_mu);
        uint32_t cb_seq = ++dev->next_ring0_seq;
        uint32_t status_slot = cb_seq % MV_WIRE_STATUS_SLOTS;
        cb->ring0_seq = cb_seq;
        cb->status_slot = status_slot;
        store_le32_raw(cb->stream.data + 8u, cb_seq);
        store_le32_raw(cb->stream.data + 12u, status_slot);

        int fence_fd = -1;
        mv_status st = dev->ops->submit_cb(dev->transport_ctx, cb->stream.data, cb->stream.len,
                                           cb_seq, status_slot, &fence_fd);
        pthread_mutex_unlock(&dev->ring0_mu);

        if (st != MV_OK) {
            pthread_mutex_lock(&cb->mu);
            snprintf(cb->error_msg, sizeof cb->error_msg, "%s", mv_last_error());
            atomic_store_explicit(&cb->status, MV_CB_STATUS_ERROR, memory_order_release);
            cb->done = true;
            pthread_cond_broadcast(&cb->cv);
            pthread_mutex_unlock(&cb->mu);
            cb_release_internal(cb);
            if (first_err == MV_OK) first_err = st;
            continue;
        }

        cb->fence_fd = fence_fd;
        atomic_store_explicit(&cb->status, MV_CB_STATUS_SCHEDULED, memory_order_release);

        mv_inflight_node* inode = (mv_inflight_node*)malloc(sizeof *inode);
        if (!inode) {
            /* Synchronously wait on fence to avoid dropping cb completion on OOM. */
            int32_t err = 0;
            char msg[56];
            memset(msg, 0, sizeof msg);
            (void)dev->ops->wait_fence(dev->transport_ctx, cb->fence_fd, cb_seq, status_slot, &err, msg);
            cb->fence_fd = -1;
            pthread_mutex_lock(&cb->mu);
            if (err != 0) {
                snprintf(cb->error_msg, sizeof cb->error_msg, "%s", msg[0] ? msg : "error");
                atomic_store_explicit(&cb->status, MV_CB_STATUS_ERROR, memory_order_release);
            } else {
                atomic_store_explicit(&cb->status, MV_CB_STATUS_COMPLETED, memory_order_release);
            }
            cb->done = true;
            pthread_cond_broadcast(&cb->cv);
            pthread_mutex_unlock(&cb->mu);
            cb_release_internal(cb);
            continue;
        }
        inode->cb = cb;
        inode->next = NULL;

        pthread_mutex_lock(&dev->comp_mu);
        if (dev->inflight_tail) {
            dev->inflight_tail->next = inode;
            dev->inflight_tail = inode;
        } else {
            dev->inflight_head = inode;
            dev->inflight_tail = inode;
        }
        pthread_cond_signal(&dev->comp_cv);
        pthread_mutex_unlock(&dev->comp_mu);
    }
    return first_err;
}

mv_status mv_command_buffer_commit(mv_command_buffer* cb) {
    mv_clear_error();
    if (!cb) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_device* dev = cb->dev;

    mv_ready_node* node = (mv_ready_node*)malloc(sizeof *node);
    if (!node) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate commit queue node");
        return MV_ERR_OUT_OF_MEMORY;
    }

    pthread_mutex_lock(&dev->submit_mu);
    int cur_st = atomic_load_explicit(&cb->status, memory_order_acquire);
    if (cur_st >= MV_CB_STATUS_COMMITTED) {
        pthread_mutex_unlock(&dev->submit_mu);
        free(node);
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "command buffer already committed");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (cb->enqueue_seq == UINT64_MAX) {
        cb->enqueue_seq = dev->next_enqueue++;
    }
    atomic_store_explicit(&cb->status, MV_CB_STATUS_COMMITTED, memory_order_release);
    cb_retain(cb);

    node->enqueue_seq = cb->enqueue_seq;
    node->cb = cb;
    node->next = NULL;

    /* Insert sorted by enqueue_seq so reverse-order commits still submit in enqueue order. */
    mv_ready_node** link = &dev->ready_head;
    while (*link && (*link)->enqueue_seq < node->enqueue_seq) {
        link = &(*link)->next;
    }
    node->next = *link;
    *link = node;

    mv_status st = flush_ready_locked(dev);
    pthread_mutex_unlock(&dev->submit_mu);
    return st;
}

mv_status mv_command_buffer_wait_until_completed(mv_command_buffer* cb) {
    mv_clear_error();
    if (!cb) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    int st_now = atomic_load_explicit(&cb->status, memory_order_acquire);
    if (st_now < MV_CB_STATUS_COMMITTED) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "cannot wait on uncommitted command buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }

    pthread_mutex_lock(&cb->mu);
    while (!cb->done) {
        pthread_cond_wait(&cb->cv, &cb->mu);
    }
    int final_st = atomic_load_explicit(&cb->status, memory_order_acquire);
    char msg[64];
    memcpy(msg, cb->error_msg, sizeof msg);
    pthread_mutex_unlock(&cb->mu);

    if (final_st == MV_CB_STATUS_ERROR) {
        mv_set_error(MV_ERR_EXECUTION, "%s", msg[0] ? msg : "command buffer execution failed");
        return MV_ERR_EXECUTION;
    }
    return MV_OK;
}

mv_command_buffer_status mv_command_buffer_get_status(const mv_command_buffer* cb) {
    if (!cb) return MV_CB_STATUS_ERROR;
    return (mv_command_buffer_status)atomic_load_explicit(&cb->status, memory_order_acquire);
}

const char* mv_command_buffer_error(const mv_command_buffer* cb) {
    if (!cb) return NULL;
    if (atomic_load_explicit(&cb->status, memory_order_acquire) != MV_CB_STATUS_ERROR) {
        return NULL;
    }
    return cb->error_msg;
}

mv_status mv_command_buffer_encode_signal_event(mv_command_buffer* cb, mv_shared_event* event,
                                                uint64_t value) {
    mv_clear_error();
    if (!cb || !event) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer or event");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_event_signal(&cb->stream, event->id, value);
}

mv_status mv_command_buffer_encode_wait_event(mv_command_buffer* cb, mv_shared_event* event,
                                              uint64_t value) {
    mv_clear_error();
    if (!cb || !event) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer or event");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_event_wait(&cb->stream, event->id, value);
}

void mv_command_buffer_release(mv_command_buffer* cb) {
    cb_release_internal(cb);
}

/* ---- Compute encoder -------------------------------------------------------------------- */

mv_status mv_compute_encoder_new(mv_command_buffer* cb, mv_dispatch_type dispatch_type,
                                 mv_compute_encoder** out_encoder) {
    mv_clear_error();
    if (!cb || !out_encoder) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer or out_encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_encoder = NULL;
    if (dispatch_type != MV_DISPATCH_SERIAL && dispatch_type != MV_DISPATCH_CONCURRENT) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "invalid dispatch_type %d", (int)dispatch_type);
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_status st = mv_encode_enc_compute(&cb->stream, (uint32_t)dispatch_type);
    if (st != MV_OK) return st;

    mv_compute_encoder* enc = (mv_compute_encoder*)calloc(1, sizeof *enc);
    if (!enc) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_compute_encoder");
        return MV_ERR_OUT_OF_MEMORY;
    }
    cb_retain(cb);
    enc->cb = cb;
    *out_encoder = enc;
    return MV_OK;
}

mv_status mv_compute_encoder_set_pipeline(mv_compute_encoder* enc, const mv_pipeline* pipe) {
    mv_clear_error();
    if (!enc || !pipe || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null/ended compute encoder or null pipeline");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_set_pipeline(&enc->cb->stream, pipe->id);
}

mv_status mv_compute_encoder_set_buffer(mv_compute_encoder* enc, const mv_buffer* buf,
                                        uint64_t offset, uint32_t index) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or ended compute encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (buf && offset > buf->blob.size) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "buffer bind offset %llu > %llu",
                     (unsigned long long)offset, (unsigned long long)buf->blob.size);
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_set_buffer(&enc->cb->stream, index, buf ? buf->blob.res : 0u, offset);
}

mv_status mv_compute_encoder_set_bytes(mv_compute_encoder* enc, const void* bytes,
                                       uint32_t length, uint32_t index) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or ended compute encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_set_bytes(&enc->cb->stream, index, bytes, length);
}

mv_status mv_compute_encoder_set_threadgroup_memory_length(mv_compute_encoder* enc,
                                                           uint32_t length, uint32_t index) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or ended compute encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (enc->cb->dev->caps.max_threadgroup_memory_length > 0 &&
        (uint64_t)length > enc->cb->dev->caps.max_threadgroup_memory_length) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "threadgroup memory %u > device limit %llu",
                     length, (unsigned long long)enc->cb->dev->caps.max_threadgroup_memory_length);
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_set_tg_mem(&enc->cb->stream, index, length);
}

mv_status mv_compute_encoder_memory_barrier_buffers(mv_compute_encoder* enc) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or ended compute encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_barrier(&enc->cb->stream);
}

mv_status mv_compute_encoder_dispatch_threadgroups(mv_compute_encoder* enc,
                                                   mv_size threadgroups,
                                                   mv_size threads_per_threadgroup) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or ended compute encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_dispatch(&enc->cb->stream, threadgroups, threads_per_threadgroup);
}

mv_status mv_compute_encoder_end(mv_compute_encoder* enc) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or already-ended compute encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    enc->ended = true;
    return mv_encode_enc_end(&enc->cb->stream);
}

void mv_compute_encoder_release(mv_compute_encoder* enc) {
    if (!enc) return;
    cb_release_internal(enc->cb);
    free(enc);
}

/* ---- Blit encoder ----------------------------------------------------------------------- */

mv_status mv_blit_encoder_new(mv_command_buffer* cb, mv_blit_encoder** out_encoder) {
    mv_clear_error();
    if (!cb || !out_encoder) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null command buffer or out_encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_encoder = NULL;
    mv_status st = mv_encode_enc_blit(&cb->stream);
    if (st != MV_OK) return st;

    mv_blit_encoder* enc = (mv_blit_encoder*)calloc(1, sizeof *enc);
    if (!enc) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_blit_encoder");
        return MV_ERR_OUT_OF_MEMORY;
    }
    cb_retain(cb);
    enc->cb = cb;
    *out_encoder = enc;
    return MV_OK;
}

mv_status mv_blit_encoder_copy_buffer(mv_blit_encoder* enc,
                                      const mv_buffer* src, uint64_t src_offset,
                                      const mv_buffer* dst, uint64_t dst_offset,
                                      uint64_t size) {
    mv_clear_error();
    if (!enc || enc->ended || !src || !dst) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null/ended blit encoder or null buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (!mv_range_fits(src_offset, size, src->blob.size) ||
        !mv_range_fits(dst_offset, size, dst->blob.size)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "blit copy range out of bounds");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_blit_copy(&enc->cb->stream, src->blob.res, dst->blob.res,
                               src_offset, dst_offset, size);
}

mv_status mv_blit_encoder_fill_buffer(mv_blit_encoder* enc,
                                      const mv_buffer* dst, uint64_t offset,
                                      uint64_t length, uint8_t value) {
    mv_clear_error();
    if (!enc || enc->ended || !dst) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null/ended blit encoder or null buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (!mv_range_fits(offset, length, dst->blob.size)) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "blit fill range out of bounds");
        return MV_ERR_INVALID_ARGUMENT;
    }
    return mv_encode_blit_fill(&enc->cb->stream, dst->blob.res, value, offset, length);
}

mv_status mv_blit_encoder_end(mv_blit_encoder* enc) {
    mv_clear_error();
    if (!enc || enc->ended) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null or already-ended blit encoder");
        return MV_ERR_INVALID_ARGUMENT;
    }
    enc->ended = true;
    return mv_encode_enc_end(&enc->cb->stream);
}

void mv_blit_encoder_release(mv_blit_encoder* enc) {
    if (!enc) return;
    cb_release_internal(enc->cb);
    free(enc);
}

/* ---- Shared events ---------------------------------------------------------------------- */

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000L);
}

mv_status mv_shared_event_new(mv_device* dev, mv_shared_event** out_event) {
    mv_clear_error();
    if (!dev || !out_event) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null device or out_event");
        return MV_ERR_INVALID_ARGUMENT;
    }
    *out_event = NULL;

    uint32_t ev_id = atomic_fetch_add_explicit(&dev->next_obj_id, 1u, memory_order_relaxed);
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_event_new(&s, 0, ev_id);
    if (st == MV_OK) {
        st = device_query(dev, &s, NULL, NULL, MV_ERR_EXECUTION);
    }
    mv_stream_free(&s);
    if (st != MV_OK) return st;

    mv_shared_event* ev = (mv_shared_event*)calloc(1, sizeof *ev);
    if (!ev) {
        device_free_object(dev, MV_OBJ_EVENT, ev_id);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate mv_shared_event");
        return MV_ERR_OUT_OF_MEMORY;
    }
    ev->dev = dev;
    ev->id = ev_id;
    *out_event = ev;
    return MV_OK;
}

mv_status mv_shared_event_signaled_value(mv_shared_event* ev, uint64_t* out_value) {
    mv_clear_error();
    if (!ev || !out_value) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null event or out_value");
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_stream s;
    mv_stream_init(&s);
    mv_status st = mv_encode_event_query(&s, 0, ev->id);
    if (st == MV_OK) {
        uint8_t* data = NULL;
        size_t len = 0;
        st = device_query(ev->dev, &s, &data, &len, MV_ERR_NOT_FOUND);
        if (st == MV_OK) {
            if (!data || len < 8u) {
                mv_set_error(MV_ERR_PROTOCOL, "short EVENT_QUERY reply (%zu bytes)", len);
                st = MV_ERR_PROTOCOL;
            } else {
                memcpy(out_value, data, 8u);
            }
        }
        free(data);
    }
    mv_stream_free(&s);
    return st;
}

mv_status mv_shared_event_wait(mv_shared_event* ev, uint64_t value, uint64_t timeout_ms) {
    mv_clear_error();
    if (!ev) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null event");
        return MV_ERR_INVALID_ARGUMENT;
    }
    uint64_t start = monotonic_ms();
    for (;;) {
        uint64_t cur = 0;
        mv_status st = mv_shared_event_signaled_value(ev, &cur);
        if (st != MV_OK) return st;
        if (cur >= value) return MV_OK;
        if (monotonic_ms() - start >= timeout_ms) {
            mv_set_error(MV_ERR_TIMEOUT, "timed out waiting for event %u >= %llu (current=%llu)",
                         ev->id, (unsigned long long)value, (unsigned long long)cur);
            return MV_ERR_TIMEOUT;
        }
        struct timespec req = { 0, 50000L }; /* 50 us */
        nanosleep(&req, NULL);
    }
}

void mv_shared_event_release(mv_shared_event* ev) {
    if (!ev) return;
    device_free_object(ev->dev, MV_OBJ_EVENT, ev->id);
    free(ev);
}
