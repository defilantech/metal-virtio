/*
 * mv_internal.h - Internal definitions for libmetal_virtio (Wire Protocol v2)
 */
#ifndef MV_INTERNAL_H
#define MV_INTERNAL_H

#include "metal_virtio.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Wire Protocol v2 constants (mirrored from docs/protocol-spec.md and poc/mtlv/mtlv_proto.h) */
#define MV_WIRE_MAGIC           0x4D544C56u /* 'MTLV' */
#define MV_WIRE_RING_CMD        0u
#define MV_WIRE_RING_QUERY      1u
#define MV_WIRE_STATUS_SLOTS    4096u
#define MV_WIRE_STATUS_SLOT_SZ  64u
#define MV_WIRE_REPLY_SIZE      (4u << 20)
#define MV_WIRE_DEFAULT_PAGE    16384u
#define MV_STAGING_MAX_SLOTS    4u
#define MV_STAGING_DEFAULT_SLOT (16u << 20)
#define MV_STAGING_MIN_SLOT     65536u
#define MV_MAX_CONST_INDEX      65536u

enum mv_wire_op {
    MV_OP_SETUP            = 1,
    MV_OP_LIBRARY_NEW      = 2,
    MV_OP_LIBRARY_NAMES    = 3,
    MV_OP_PIPELINE_NEW     = 4,
    MV_OP_EVENT_NEW        = 5,
    MV_OP_EVENT_QUERY      = 6,
    MV_OP_OBJECT_FREE      = 7,
    MV_OP_MEMORY_INFO      = 8,
    MV_OP_QUOTA_GRANT      = 11,
    MV_OP_QUOTA_REVOKE     = 12,
    MV_OP_QUOTA_ATTACH     = 13,
    MV_OP_LIBRARY_NEW_DATA = 14,

    MV_OP_CB_BEGIN         = 16,
    MV_OP_ENC_COMPUTE      = 17,
    MV_OP_SET_PIPELINE     = 18,
    MV_OP_SET_BUFFER       = 19,
    MV_OP_SET_BYTES        = 20,
    MV_OP_SET_TG_MEM       = 21,
    MV_OP_DISPATCH         = 22,
    MV_OP_BARRIER          = 23,
    MV_OP_ENC_BLIT         = 24,
    MV_OP_BLIT_COPY        = 25,
    MV_OP_BLIT_FILL        = 26,
    MV_OP_ENC_END          = 27,
    MV_OP_EVENT_SIGNAL     = 28,
    MV_OP_EVENT_WAIT       = 29
};

enum mv_wire_obj_type {
    MV_OBJ_LIBRARY  = 1,
    MV_OBJ_PIPELINE = 2,
    MV_OBJ_EVENT    = 3
};

/* Raw 320-byte mtlv_caps payload from GET_CAPSET */
typedef struct mv_wire_caps {
    uint32_t magic;
    uint32_t version;
    uint64_t shm_size;
    uint32_t host_page_size;
    uint32_t max_buffer_bindings;
    char     name[MV_DEVICE_NAME_MAX];
    uint64_t max_buffer_length;
    uint64_t recommended_max_working_set_size;
    uint64_t max_threadgroup_memory_length;
    uint32_t has_unified_memory;
    uint32_t location;
    uint32_t n_families;
    int32_t  families[MV_MAX_FAMILIES];
    uint32_t pad;
} mv_wire_caps;

_Static_assert(sizeof(mv_wire_caps) == 320, "mv_wire_caps must be 320 bytes");

typedef struct mv_wire_reply {
    uint32_t seq;
    int32_t  err;
    uint32_t len;
    uint32_t pad;
} mv_wire_reply;

typedef struct mv_wire_status {
    uint32_t seq;
    int32_t  err;
    char     msg[56];
} mv_wire_status;

typedef struct mv_wire_pipeline_info {
    uint32_t max_total_threads_per_threadgroup;
    uint32_t thread_execution_width;
    uint32_t static_threadgroup_memory_length;
    uint32_t pad;
} mv_wire_pipeline_info;

/* Dynamic little-endian byte stream for building Wire Protocol v2 records */
typedef struct mv_stream {
    uint8_t* data;
    size_t   len;
    size_t   cap;
} mv_stream;

void      mv_stream_init(mv_stream* s);
void      mv_stream_free(mv_stream* s);
mv_status mv_stream_reserve(mv_stream* s, size_t additional);
mv_status mv_stream_put_bytes(mv_stream* s, const void* src, size_t n);
mv_status mv_stream_put_u32(mv_stream* s, uint32_t v);
mv_status mv_stream_put_u64(mv_stream* s, uint64_t v);
mv_status mv_stream_pad4(mv_stream* s);
mv_status mv_stream_put_str(mv_stream* s, const char* str, size_t len);
mv_status mv_stream_begin_record(mv_stream* s, uint32_t op, size_t* out_offset);
mv_status mv_stream_end_record(mv_stream* s, size_t offset);

/* Pure wire record encoders (also unit-tested directly) */
mv_status mv_encode_setup(mv_stream* s, uint32_t seq, uint32_t reply_res, uint32_t status_res);
mv_status mv_encode_quota_attach(mv_stream* s, uint32_t seq, const uint8_t token[32]);
mv_status mv_encode_library_new_data(mv_stream* s, uint32_t seq, uint32_t lib_id,
                                     const void* data, size_t len);
mv_status mv_encode_library_new_source(mv_stream* s, uint32_t seq, uint32_t lib_id,
                                       const char* source, size_t source_len,
                                       const mv_compile_options* opts);
mv_status mv_encode_library_names(mv_stream* s, uint32_t seq, uint32_t lib_id);
mv_status mv_encode_pipeline_new(mv_stream* s, uint32_t seq, uint32_t pipe_id, uint32_t lib_id,
                                 const char* fn_name, const mv_function_constant* consts,
                                 uint32_t const_count);
mv_status mv_encode_event_new(mv_stream* s, uint32_t seq, uint32_t event_id);
mv_status mv_encode_event_query(mv_stream* s, uint32_t seq, uint32_t event_id);
mv_status mv_encode_object_free(mv_stream* s, uint32_t seq, uint32_t obj_type, uint32_t obj_id);
mv_status mv_encode_memory_info(mv_stream* s, uint32_t seq);

mv_status mv_encode_cb_begin(mv_stream* s, uint32_t cb_seq, uint32_t status_slot);
mv_status mv_encode_enc_compute(mv_stream* s, uint32_t concurrent);
mv_status mv_encode_set_pipeline(mv_stream* s, uint32_t pipe_id);
mv_status mv_encode_set_buffer(mv_stream* s, uint32_t index, uint32_t res_id, uint64_t offset);
mv_status mv_encode_set_bytes(mv_stream* s, uint32_t index, const void* bytes, uint32_t len);
mv_status mv_encode_set_tg_mem(mv_stream* s, uint32_t index, uint32_t len);
mv_status mv_encode_dispatch(mv_stream* s, mv_size tg, mv_size tptg);
mv_status mv_encode_barrier(mv_stream* s);
mv_status mv_encode_enc_blit(mv_stream* s);
mv_status mv_encode_blit_copy(mv_stream* s, uint32_t src_res, uint32_t dst_res,
                              uint64_t src_off, uint64_t dst_off, uint64_t size);
mv_status mv_encode_blit_fill(mv_stream* s, uint32_t res_id, uint8_t value,
                              uint64_t off, uint64_t len);
mv_status mv_encode_enc_end(mv_stream* s);
mv_status mv_encode_event_signal(mv_stream* s, uint32_t event_id, uint64_t value);
mv_status mv_encode_event_wait(mv_stream* s, uint32_t event_id, uint64_t value);

/* Alignment, range, staging, quota & capability helpers */
bool      mv_align_up_u64(uint64_t value, uint64_t alignment, uint64_t* out);
bool      mv_range_fits(uint64_t offset, uint64_t length, uint64_t total);
uint64_t  mv_compute_staging_slot_size(uint64_t requested, uint64_t shm_size, uint32_t page_size);
uint64_t  mv_tier2_plan_chunk(uint64_t remaining, uint64_t slot_size);
bool      mv_parse_quota_token(const char* hex, uint8_t out[32]);
mv_status mv_decode_caps(const mv_wire_caps* raw, mv_device_caps* out);

/* Error handling helpers */
void      mv_set_error(mv_status code, const char* fmt, ...);
mv_status mv_status_from_errno(int errnum);

/* Low-level blob handle owned by transport */
typedef struct mv_blob {
    uint32_t bo;
    uint32_t res;
    void*    map;
    uint64_t size;
    bool     mapped;
} mv_blob;

/* Transport abstraction (backed by DRM virtio-gpu on Linux, or mock transport in unit tests) */
typedef struct mv_transport_ops {
    mv_status (*blob_create)(void* ctx, uint64_t aligned_size, bool mappable, mv_blob* out_blob);
    void      (*blob_destroy)(void* ctx, mv_blob* blob);
    mv_status (*query)(void* ctx, const uint8_t* payload, size_t len,
                       uint8_t** out_data, size_t* out_len, int32_t* out_host_err);
    mv_status (*submit_cb)(void* ctx, const uint8_t* payload, size_t len, uint32_t cb_seq,
                           uint32_t status_slot, int* out_fence_fd);
    mv_status (*wait_fence)(void* ctx, int fence_fd, uint32_t cb_seq, uint32_t status_slot,
                            int32_t* out_err, char out_msg[56]);
    void      (*close_transport)(void* ctx);
} mv_transport_ops;

/* Staging slot for Tier-2 streaming transfers */
typedef struct mv_staging_slot {
    mv_blob  blob;
    bool     in_flight;
    int      fence_fd;
    uint32_t cb_seq;
    uint32_t status_slot;
} mv_staging_slot;

/* Internal device creation hook for unit tests using a custom transport */
mv_status mv_device_open_with_transport(const mv_device_caps* caps,
                                        const mv_transport_ops* ops,
                                        void* transport_ctx,
                                        uint32_t staging_slot_count,
                                        uint64_t staging_slot_bytes,
                                        mv_device** out_device);

/* Linux virtio-gpu transport factory (implemented in mv_virtio.c) */
mv_status mv_virtio_open(const mv_device_options* options,
                         mv_device_caps* out_caps,
                         const mv_transport_ops** out_ops,
                         void** out_ctx);

#endif /* MV_INTERNAL_H */
