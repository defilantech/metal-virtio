/*
 * metal_virtio.h - Versioned C11 guest ABI for metal-virtio (Wire Protocol v2)
 *
 * Exposes Apple Silicon Metal compute over Linux virtio-gpu (capset 24, protocol v2)
 * with zero C++ dependencies, explicit ABI versioning, first-class AOT .metallib
 * loading, Tier-1 zero-copy PCI BAR shared buffers, and Tier-2 host-backed private
 * streaming buffers that scale past the PCI BAR aperture.
 *
 * All functions return mv_status (MV_OK == 0 on success) or a handle/value. On error,
 * call mv_last_error() on the same thread for a human-readable diagnostic string.
 */
#ifndef METAL_VIRTIO_H
#define METAL_VIRTIO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__) || defined(__clang__)
#define MV_API __attribute__((visibility("default")))
#else
#define MV_API
#endif

/* Semantic ABI versioning */
#define MV_ABI_VERSION_MAJOR 1u
#define MV_ABI_VERSION_MINOR 0u
#define MV_ABI_VERSION_PATCH 0u
#define MV_ABI_VERSION       1u

/* Protocol & capability array bounds */
#define MV_CAPSET_ID         24u
#define MV_PROTOCOL_VERSION  2u
#define MV_MAX_FAMILIES      32u
#define MV_DEVICE_NAME_MAX   128u
#define MV_MAX_BUFFER_SLOTS  31u
#define MV_MAX_INLINE_BYTES  4096u

/* Structured status codes (no exceptions cross the C ABI boundary) */
typedef enum mv_status {
    MV_OK                   = 0,
    MV_ERR_INVALID_ARGUMENT = -1,
    MV_ERR_NO_DEVICE        = -2,
    MV_ERR_UNSUPPORTED      = -3,
    MV_ERR_OUT_OF_MEMORY    = -4,
    MV_ERR_IO               = -5,
    MV_ERR_PROTOCOL         = -6,
    MV_ERR_COMPILE          = -7,
    MV_ERR_NOT_FOUND        = -8,
    MV_ERR_TIMEOUT          = -9,
    MV_ERR_EXECUTION        = -10,
    MV_ERR_QUOTA            = -11,
    MV_ERR_INTERNAL         = -12
} mv_status;

/* Metal GPU family identifiers matching MTLGPUFamily raw values */
typedef enum mv_gpu_family {
    MV_GPU_FAMILY_APPLE7   = 1007,
    MV_GPU_FAMILY_APPLE8   = 1008,
    MV_GPU_FAMILY_APPLE9   = 1009,
    MV_GPU_FAMILY_APPLE10  = 1010,
    MV_GPU_FAMILY_APPLE11  = 1011,
    MV_GPU_FAMILY_MAC2     = 2002,
    MV_GPU_FAMILY_COMMON3  = 3003,
    MV_GPU_FAMILY_METAL3   = 5001,
    MV_GPU_FAMILY_METAL4   = 5002
} mv_gpu_family;

/* Metal device location matching MTLDeviceLocation */
typedef enum mv_device_location {
    MV_DEVICE_LOCATION_BUILTIN  = 0,
    MV_DEVICE_LOCATION_SLOT     = 1,
    MV_DEVICE_LOCATION_EXTERNAL = 2
} mv_device_location;

/* Buffer storage tier */
typedef enum mv_buffer_tier {
    /* Tier-1: guest-mappable zero-copy PCI BAR HOST3D blob (mv_buffer_contents() non-NULL). */
    MV_BUFFER_TIER1_SHARED  = 1,
    /* Tier-2: non-mappable host-backed HOST3D blob scaling past the PCI BAR limit.
     * Access CPU data via mv_buffer_write()/mv_buffer_read() (uses the device's staging ring)
     * or GPU blits. */
    MV_BUFFER_TIER2_PRIVATE = 2
} mv_buffer_tier;

/* Compute encoder dispatch ordering */
typedef enum mv_dispatch_type {
    MV_DISPATCH_SERIAL     = 0,
    MV_DISPATCH_CONCURRENT = 1
} mv_dispatch_type;

/* Command buffer lifecycle status */
typedef enum mv_command_buffer_status {
    MV_CB_STATUS_NOT_ENQUEUED = 0,
    MV_CB_STATUS_ENQUEUED     = 1,
    MV_CB_STATUS_COMMITTED    = 2,
    MV_CB_STATUS_SCHEDULED    = 3,
    MV_CB_STATUS_COMPLETED    = 4,
    MV_CB_STATUS_ERROR        = 5
} mv_command_buffer_status;

/* Function constant value types (Wire Protocol v2) */
typedef enum mv_const_type {
    MV_CONST_SHORT = 1,
    MV_CONST_INT   = 2,
    MV_CONST_BOOL  = 3
} mv_const_type;

/* 3D grid / threadgroup dimensions */
typedef struct mv_size {
    uint32_t width;
    uint32_t height;
    uint32_t depth;
} mv_size;

/* Device open options (pass NULL for defaults; set struct_size = sizeof(mv_device_options)) */
typedef struct mv_device_options {
    uint32_t    struct_size;
    const char* render_node;        /* NULL -> $MTLV_RENDER_NODE or "/dev/dri/renderD128" */
    const char* quota_token_hex;    /* NULL -> $METAL_VIRTIO_QUOTA_TOKEN (optional 64-char hex) */
    uint32_t    staging_slot_count; /* 0 -> default (4), clamped to [1, 4] */
    uint64_t    staging_slot_bytes; /* 0 -> default (16 MiB, clamped to shm_size / 8) */
} mv_device_options;

/* Device capabilities decoded from Wire Protocol v2 mtlv_caps */
typedef struct mv_device_caps {
    uint32_t struct_size;
    uint32_t protocol_version;
    uint64_t shm_size;
    uint32_t host_page_size;
    uint32_t max_buffer_bindings;
    char     name[MV_DEVICE_NAME_MAX];
    uint64_t max_buffer_length;
    uint64_t recommended_max_working_set_size;
    uint64_t max_threadgroup_memory_length;
    uint32_t has_unified_memory;
    uint32_t location;
    uint32_t supports_metal3;
    uint32_t supports_metal4;
    uint32_t max_apple_family;
    uint32_t n_families;
    int32_t  families[MV_MAX_FAMILIES];
} mv_device_caps;

/* Live host memory accounting from MTLV_OP_MEMORY_INFO */
typedef struct mv_memory_info {
    uint64_t current_allocated_size;
    uint64_t recommended_working_set_size;
} mv_memory_info;

/* Preprocessor macro definition for optional MSL compilation */
typedef struct mv_macro {
    const char* name;
    const char* value;
} mv_macro;

/* Options for mv_library_new_with_source (pass NULL for defaults) */
typedef struct mv_compile_options {
    uint32_t        struct_size;
    uint32_t        language_version; /* 0 = default, (3u << 16) = Metal 3.0, (4u << 16) = Metal 4.0 */
    const mv_macro* macros;
    uint32_t        macro_count;
} mv_compile_options;

/* Function specialization constant */
typedef struct mv_function_constant {
    uint32_t      index;
    mv_const_type type;
    uint32_t      value;
} mv_function_constant;

/* Compute pipeline state execution limits */
typedef struct mv_pipeline_info {
    uint32_t max_total_threads_per_threadgroup;
    uint32_t thread_execution_width;
    uint32_t static_threadgroup_memory_length;
} mv_pipeline_info;

/* Opaque handle types */
typedef struct mv_device          mv_device;
typedef struct mv_buffer          mv_buffer;
typedef struct mv_library         mv_library;
typedef struct mv_function        mv_function;
typedef struct mv_pipeline        mv_pipeline;
typedef struct mv_command_queue   mv_command_queue;
typedef struct mv_command_buffer  mv_command_buffer;
typedef struct mv_compute_encoder mv_compute_encoder;
typedef struct mv_blit_encoder    mv_blit_encoder;
typedef struct mv_shared_event    mv_shared_event;

/* ---- ABI version & error diagnostics ---------------------------------------------------- */

MV_API uint32_t    mv_abi_version(void);
MV_API const char* mv_status_string(mv_status status);
MV_API const char* mv_last_error(void);
MV_API void        mv_clear_error(void);

/* ---- Device lifecycle & capabilities ---------------------------------------------------- */

MV_API mv_status mv_device_open(const mv_device_options* options, mv_device** out_device);
MV_API void      mv_device_close(mv_device* device);
MV_API mv_status mv_device_get_caps(const mv_device* device, mv_device_caps* out_caps);
MV_API bool      mv_device_supports_family(const mv_device* device, int32_t family);
MV_API mv_status mv_device_query_memory_info(mv_device* device, mv_memory_info* out_info);
MV_API uint64_t  mv_device_guest_allocated_bytes(const mv_device* device);

/* ---- Tier-1 shared & Tier-2 host-backed buffers ----------------------------------------- */

MV_API mv_status      mv_buffer_new(mv_device* device, uint64_t length, mv_buffer_tier tier,
                                    mv_buffer** out_buffer);
MV_API void           mv_buffer_release(mv_buffer* buffer);
MV_API void*          mv_buffer_contents(const mv_buffer* buffer);
MV_API uint64_t       mv_buffer_length(const mv_buffer* buffer);
MV_API uint64_t       mv_buffer_aligned_size(const mv_buffer* buffer);
MV_API mv_buffer_tier mv_buffer_tier_of(const mv_buffer* buffer);
MV_API uint32_t       mv_buffer_resource_id(const mv_buffer* buffer);

/* Stream data between host CPU memory and a Tier-1 or Tier-2 buffer.
 * For Tier-1 shared buffers this performs a direct memcpy; for Tier-2 private buffers
 * this streams in page-aligned chunks through the device's reusable multi-slot staging ring. */
MV_API mv_status mv_buffer_write(mv_buffer* buffer, uint64_t dst_offset, const void* src, uint64_t length);
MV_API mv_status mv_buffer_read(mv_buffer* buffer, uint64_t src_offset, void* dst, uint64_t length);

/* ---- Libraries, functions & compute pipelines ------------------------------------------- */

/* First-class AOT .metallib binary loader (Wire Protocol v2 MTLV_OP_LIBRARY_NEW_DATA). */
MV_API mv_status mv_library_new_with_data(mv_device* device, const void* data, size_t length,
                                          mv_library** out_library);

/* Optional MSL source compilation (Wire Protocol v2 MTLV_OP_LIBRARY_NEW). */
MV_API mv_status mv_library_new_with_source(mv_device* device, const char* source, size_t length,
                                            const mv_compile_options* options,
                                            mv_library** out_library);

/* Copies NUL-separated function names into out_buf (or writes required length when out_buf == NULL). */
MV_API mv_status mv_library_get_function_names(mv_library* library, char* out_buf, size_t buf_cap,
                                               size_t* out_len);
MV_API void      mv_library_release(mv_library* library);

MV_API mv_status   mv_function_new(mv_library* library, const char* name,
                                   const mv_function_constant* constants, uint32_t constant_count,
                                   mv_function** out_function);
MV_API const char* mv_function_name(const mv_function* function);
MV_API void        mv_function_release(mv_function* function);

MV_API mv_status mv_pipeline_new(mv_device* device, const mv_function* function,
                                 mv_pipeline** out_pipeline);
MV_API mv_status mv_pipeline_get_info(const mv_pipeline* pipeline, mv_pipeline_info* out_info);
MV_API void      mv_pipeline_release(mv_pipeline* pipeline);

/* ---- Command queues, command buffers & encoders ----------------------------------------- */

MV_API mv_status mv_command_queue_new(mv_device* device, mv_command_queue** out_queue);
MV_API void      mv_command_queue_release(mv_command_queue* queue);

MV_API mv_status mv_command_buffer_new(mv_command_queue* queue, mv_command_buffer** out_cb);
MV_API mv_status mv_command_buffer_enqueue(mv_command_buffer* cb);
MV_API mv_status mv_command_buffer_commit(mv_command_buffer* cb);
MV_API mv_status mv_command_buffer_wait_until_completed(mv_command_buffer* cb);
MV_API mv_command_buffer_status mv_command_buffer_get_status(const mv_command_buffer* cb);
MV_API const char*              mv_command_buffer_error(const mv_command_buffer* cb);
MV_API mv_status mv_command_buffer_encode_signal_event(mv_command_buffer* cb, mv_shared_event* event,
                                                       uint64_t value);
MV_API mv_status mv_command_buffer_encode_wait_event(mv_command_buffer* cb, mv_shared_event* event,
                                                     uint64_t value);
MV_API void      mv_command_buffer_release(mv_command_buffer* cb);

MV_API mv_status mv_compute_encoder_new(mv_command_buffer* cb, mv_dispatch_type dispatch_type,
                                        mv_compute_encoder** out_encoder);
MV_API mv_status mv_compute_encoder_set_pipeline(mv_compute_encoder* encoder,
                                                 const mv_pipeline* pipeline);
MV_API mv_status mv_compute_encoder_set_buffer(mv_compute_encoder* encoder,
                                               const mv_buffer* buffer, uint64_t offset,
                                               uint32_t index);
MV_API mv_status mv_compute_encoder_set_bytes(mv_compute_encoder* encoder, const void* bytes,
                                              uint32_t length, uint32_t index);
MV_API mv_status mv_compute_encoder_set_threadgroup_memory_length(mv_compute_encoder* encoder,
                                                                  uint32_t length, uint32_t index);
MV_API mv_status mv_compute_encoder_memory_barrier_buffers(mv_compute_encoder* encoder);
MV_API mv_status mv_compute_encoder_dispatch_threadgroups(mv_compute_encoder* encoder,
                                                          mv_size threadgroups,
                                                          mv_size threads_per_threadgroup);
MV_API mv_status mv_compute_encoder_end(mv_compute_encoder* encoder);
MV_API void      mv_compute_encoder_release(mv_compute_encoder* encoder);

MV_API mv_status mv_blit_encoder_new(mv_command_buffer* cb, mv_blit_encoder** out_encoder);
MV_API mv_status mv_blit_encoder_copy_buffer(mv_blit_encoder* encoder,
                                             const mv_buffer* src, uint64_t src_offset,
                                             const mv_buffer* dst, uint64_t dst_offset,
                                             uint64_t size);
MV_API mv_status mv_blit_encoder_fill_buffer(mv_blit_encoder* encoder,
                                             const mv_buffer* dst, uint64_t offset,
                                             uint64_t length, uint8_t value);
MV_API mv_status mv_blit_encoder_end(mv_blit_encoder* encoder);
MV_API void      mv_blit_encoder_release(mv_blit_encoder* encoder);

/* ---- Shared events & fences ------------------------------------------------------------- */

MV_API mv_status mv_shared_event_new(mv_device* device, mv_shared_event** out_event);
MV_API mv_status mv_shared_event_signaled_value(mv_shared_event* event, uint64_t* out_value);
MV_API mv_status mv_shared_event_wait(mv_shared_event* event, uint64_t value, uint64_t timeout_ms);
MV_API void      mv_shared_event_release(mv_shared_event* event);

#ifdef __cplusplus
}
#endif

#endif /* METAL_VIRTIO_H */
