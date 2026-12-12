// Generic Objective-C message executor for the metal-cpp guest path (op MSG_BATCH, protocol in
// poc/mtlcpp/runtime/mtlcpp_wire.h). Objects live in a per-context handle table; the guest picks
// every handle.
#pragma once
#include <dispatch/dispatch.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns the MTLBuffer the host already made over a guest blob resource (unretained), or NULL.
typedef void* (*msgexec_blob_fn)(void* user, uint32_t res);

// Reserves `size` bytes of private GPU memory against the device's GPU memory budget.
// Returns nonzero and writes a nonzero lease id to *out_lease if allowed, or 0 if refused.
typedef int (*msgexec_mem_reserve_fn)(void* user, uint64_t size, uint64_t* out_lease);
// Releases a previously reserved private GPU memory lease once the Metal object is deallocated.
// May be called from any thread (including Metal's completion/dealloc threads).
typedef void (*msgexec_mem_release_fn)(void* user, uint64_t lease);

// `queue` is the context's serial queue: batches, event takes and the continuation of a batch after
// a blocking wait all run on it.
void*   msgexec_new(msgexec_blob_fn blob, void* user, dispatch_queue_t queue);
// Configures the device's GPU memory budget (in bytes) and private allocation accounting callbacks.
// Call on `queue` before running guest batches; `max_gpu_bytes == 0` leaves working-set reporting uncapped.
void    msgexec_set_memory_budget(void* ctx, uint64_t max_gpu_bytes,
                                  msgexec_mem_reserve_fn reserve,
                                  msgexec_mem_release_fn release, void* user);
void    msgexec_free(void* ctx);
// Called with a batch's reply (for its last message) or, when err is nonzero, a NUL-terminated
// error message. On the context's queue.
typedef void (*msgexec_done_fn)(void* user, int32_t err, const uint8_t* reply, size_t len);
// Runs one batch; call on the context's queue. `done` runs at once, or, when the batch reaches a
// blocking wait (waitUntilCompleted, waitUntilScheduled, waitUntilSignaledValue:timeoutMS:), after
// that wait: the wait runs off the queue, so other batches (other guest threads) run meanwhile.
void    msgexec_run(void* ctx, const uint8_t* body, size_t len, msgexec_done_fn done, void* user);

// Events from blocks the host passed to Metal on the guest's behalf (mtlcpp_wire.h).
// msgexec_events_wait arranges one call of `ready(user)`, from any thread, as soon as an event is
// pending (at once if one already is). Returns nonzero if a wait is already registered.
typedef void (*msgexec_ready_fn)(void* user);
int32_t msgexec_events_wait(void* ctx, msgexec_ready_fn ready, void* user);
// Withdraws a registered wait (the context is going away); returns its `user`, or NULL if none.
void*   msgexec_events_cancel(void* ctx);
// Moves pending events into `out` (the event records, without the blob header) as far as they fit.
// Call on the context's queue: object arguments are bound to handles. Returns the event count.
uint32_t msgexec_events_take(void* ctx, uint8_t* out, size_t cap, size_t* len);

#ifdef __cplusplus
}
#endif
