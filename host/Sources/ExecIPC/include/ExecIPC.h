// Plumbing between mvgpu-host (the VM process) and mvgpu-exec (one sandboxed Metal executor per
// guest context): shared memory for blobs, and framed messages over a UNIX socket pair that can
// carry a file descriptor.
//
// A message is a header {u32 type, u32 flags, u64 id, u64 len} followed by `len` payload bytes.
// A descriptor, if any, travels with the header (SCM_RIGHTS).
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    // VM process -> executor
    EXEC_MSG_BATCH = 1,       // id: batch; payload: an MTLV_OP_MSG_BATCH body (mtlcpp_wire.h)
    EXEC_MSG_EVENTS_WAIT = 2, // id: wait; payload: u32 capacity (bytes the event records may take)
    EXEC_MSG_BLOB = 3,        // id: the request; payload: u32 res, u32 ok, u64 size; fd: its memory if ok
    EXEC_MSG_BLOB_GONE = 4,   // payload: u32 res (the guest freed it)
    // executor -> VM process
    EXEC_MSG_REPLY = 10,      // id: batch; payload: i32 err, then the reply (mtlcpp_wire.h)
    EXEC_MSG_EVENTS = 11,     // id: wait; payload: u32 count, then the event records
    EXEC_MSG_NEED_BLOB = 12,  // id: a request; payload: u32 res
    EXEC_MSG_HELLO = 13,      // payload: text (the sandbox self-check), logged by the VM process
};

// Shared memory of `size` bytes, already unlinked: the descriptor is the only way to it.
// Returns the descriptor, or -1 with errno set.
int exec_shm_create(size_t size);

// Sends one message (and `fd` if >= 0). Not thread-safe: callers serialize. Returns 0 or -errno.
int exec_send(int sock, uint32_t type, uint64_t id, const void* payload, size_t len, int fd);

// Receives one message. *payload is malloc'd (free it); *fd is -1 or a received descriptor.
// Returns 0, 1 at end of stream, or -errno.
int exec_recv(int sock, uint32_t* type, uint64_t* id, void** payload, size_t* len, int* fd);

// Starts `path` with one end of a new socket pair as its descriptor 3; *sock gets the other end.
// Returns the child's pid, or -errno.
pid_t exec_spawn(const char* path, int* sock);

#ifdef __cplusplus
}
#endif
