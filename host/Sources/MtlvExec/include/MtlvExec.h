// Objective-C executor for the mtlv guest path (poc/mtlv/mtlv_proto.h). Runs inside each
// context's sandboxed mvgpu-exec process (or in-process under MVGPU_EXEC=inprocess).
#pragma once
#include <dispatch/dispatch.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns the MTLBuffer over a guest blob resource (unretained), or NULL if the context does not
// own it. Called on the context's serial queue.
typedef void* (*mtlvexec_blob_fn)(void* user, uint32_t res);

// Ring-1 query reply callback. `err` is 0 on success or nonzero with a NUL-terminated error message.
// Runs on the context's serial queue.
typedef void (*mtlvexec_query_done_fn)(void* user, int32_t err, const uint8_t* reply, size_t len);

// Ring-0 command buffer completion callback. `seq` and `slot` come from CB_BEGIN; `err` is 0 or -1;
// `err_msg` is NULL on success or a NUL-terminated string on failure. Runs on the context's serial
// queue.
typedef void (*mtlvexec_cb_done_fn)(void* user, uint32_t seq, uint32_t slot, int32_t err,
                                    const char* err_msg, uint32_t dispatches);

// Creates an mtlv executor on `queue` (serial). `max_objects` caps libraries + pipelines + events +
// pending compiles; `max_in_flight` caps outstanding command buffers.
void* mtlvexec_new(mtlvexec_blob_fn blob, void* user, dispatch_queue_t queue,
                   uint32_t max_objects, uint32_t max_in_flight);

// Updates per-context limits before work runs. Call on `queue`.
void mtlvexec_configure(void* ctx, uint32_t max_objects, uint32_t max_in_flight);

// Sets the device's GPU memory budget (in bytes) reported by MEMORY_INFO; 0 means uncapped beyond
// the Metal device's recommendedMaxWorkingSetSize. Call on `queue`.
void mtlvexec_set_memory_budget(void* ctx, uint64_t max_gpu_bytes);

// Signals every event any in-flight command buffer waits on and marks the context dead (frees once
// pending async work finishes). Call on `queue`.
void mtlvexec_free(void* ctx);

// Handles one ring-1 query record (LIBRARY_NEW, LIBRARY_NAMES, PIPELINE_NEW, EVENT_NEW,
// EVENT_QUERY, OBJECT_FREE, MEMORY_INFO). Call on `queue`.
void mtlvexec_query(void* ctx, const uint8_t* payload, size_t len,
                    mtlvexec_query_done_fn done, void* user);

// Encodes and commits one ring-0 command buffer. Call on `queue`.
void mtlvexec_submit_cb(void* ctx, const uint8_t* payload, size_t len,
                        mtlvexec_cb_done_fn done, void* user);

// Filters Metal compiler diagnostics to keep only blocks about the guest's own source
// (program_source), dropping #included host files. Caller must free() the returned string.
char* mtlvexec_guest_safe_diagnostics(const char* text);

// Checks whether a preprocessor macro name/value is safe to pass to MTLCompileOptions.
int mtlvexec_macro_is_safe(const char* name, size_t name_len, const char* value, size_t value_len);

#ifdef __cplusplus
}
#endif
