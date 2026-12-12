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
    EXEC_MSG_BLOB = 3,        // id: the request; payload: u32 res, u32 ok, u64 size, u64 lease_id; fd: its memory if ok
    EXEC_MSG_BLOB_GONE = 4,   // payload: u32 res (the guest freed it)
    EXEC_MSG_MTLV_CONFIG = 5, // payload: u32 max_objects, u32 max_in_flight
    EXEC_MSG_MTLV_QUERY = 6,  // id: query; payload: raw ring-1 mtlv query record
    EXEC_MSG_MTLV_CB = 7,     // id: cb; payload: raw ring-0 mtlv command buffer records
    EXEC_MSG_MEM_CONFIG = 8,  // payload: u64 max_gpu_bytes (configured GPU memory budget)
    EXEC_MSG_MEM_RESULT = 9,  // id: request; payload: u32 ok, u32 pad, u64 lease_id
    // executor -> VM process
    EXEC_MSG_REPLY = 10,      // id: batch or query; payload: i32 err, then the reply bytes
    EXEC_MSG_EVENTS = 11,     // id: wait; payload: u32 count, then the event records
    EXEC_MSG_NEED_BLOB = 12,  // id: a request; payload: u32 res
    EXEC_MSG_HELLO = 13,      // payload: text (the sandbox self-check), logged by the VM process
    EXEC_MSG_MTLV_CB_DONE = 14, // id: cb; payload: u32 seq, u32 slot, i32 err, u32 dispatches, err_msg bytes
    EXEC_MSG_BLOB_FREED = 15,   // id: lease_id; payload: u32 res (MTLBuffer deallocator ran)
    EXEC_MSG_MEM_RESERVE = 16,  // id: request; payload: u64 size (private GPU allocation request)
    EXEC_MSG_MEM_RELEASE = 17,  // id: lease_id; payload: empty (private GPU allocation freed)
};

// The largest message either side accepts. A batch is at most one control request (64 MiB, the device's
// limit); a reply fits the reply blob. A peer that announces more is treated as broken.
#define EXEC_MAX_MESSAGE (64ull << 20)

// Shared memory of `size` bytes, already unlinked: the descriptor is the only way to it.
// Returns the descriptor, or -1 with errno set.
int exec_shm_create(size_t size);

// Sends one message (and `fd` if >= 0). Not thread-safe: callers serialize. Returns 0 or -errno.
int exec_send(int sock, uint32_t type, uint64_t id, const void* payload, size_t len, int fd);

// Receives one message. *payload is malloc'd (free it); *fd is -1 or a received descriptor.
// Returns 0, 1 at end of stream, or -errno.
int exec_recv(int sock, uint32_t* type, uint64_t* id, void** payload, size_t* len, int* fd);

// Starts `path` with one end of a new socket pair as its descriptor 3 and exactly the environment `envp`
// (NULL-terminated; nothing of the caller's); *sock gets the other end. Standard input is /dev/null;
// standard output and error go to a pipe whose read end is *logfd (the caller escapes and rate-limits what
// comes out). The child leads a process group of its own, so it cannot see this process or its siblings.
// It is tracked until exec_reap collects it, for exec_kill_all. Returns the child's pid, or -errno.
pid_t exec_spawn(const char* path, char* const envp[], int* sock, int* logfd);

// waitpid(pid, status, WNOHANG) that stops tracking pid once it is collected, so exec_kill_all never
// signals a recycled pid. Returns waitpid's result.
pid_t exec_reap(pid_t pid, int* status);

// SIGKILLs every executor started and not yet collected: the device is stopping or this process is
// exiting, and a compromised executor would ignore its closed socket. Safe in a signal handler.
void exec_kill_all(void);

#ifdef __cplusplus
}
#endif
