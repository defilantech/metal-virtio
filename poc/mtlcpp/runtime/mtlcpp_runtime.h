// Guest runtime for Apple's metal-cpp on Linux: the Objective-C runtime functions metal-cpp calls,
// implemented by decoding each message from the registers (AAPCS64) using the generated signature
// table and handing it to a backend (the virtio transport in the guest, a recorder in tests).
#pragma once
#include <stddef.h>
#include <stdint.h>

#include <objc/runtime.h>

#include "mtlcpp_sigs.h"

#ifdef __cplusplus
extern "C" {
#endif

// Registers saved by the objc_msgSend trampoline. Layout is shared with msgsend_aarch64.S.
typedef struct {
    uint64_t x[9];      // x0..x8 at entry; x0/x1 carry an integer or small-struct result back
    uint64_t stret;     // 1 when entered through objc_msgSend_stret (result buffer in x0)
    uint8_t  v[8][16];  // q0..q7 at entry; v0..v3 carry a floating-point result back
    uint64_t stack;     // address of the first stack-passed argument
    uint64_t pad;
} mtlcpp_regs;

enum { MTLCPP_MAX_ARGS = 16, MTLCPP_MAX_INLINE = 48 };

// One argument or result. Integers and floating-point values are stored little-endian in data
// (size = their width), structs by value, objects as their 64-bit handle, selectors as their name
// in ptr, and C strings and other pointers in ptr (guest addresses).
typedef struct {
    const char* kind;   // kind token from the table: "Q", "d", "@", "{3}", "^v", "?" ...
    uint16_t    size;
    uint8_t     data[MTLCPP_MAX_INLINE];
    const void* ptr;
} mtlcpp_val;

typedef struct {
    const mtlcpp_sig* sig;
    const char*       selector;
    const char*       receiver_class;  // C++ class of the receiver, e.g. "MTL::Device"
    int               is_class;        // receiver is a class object (alloc and class methods)
    uint64_t          receiver;        // handle; 0 for class receivers
    const void*       receiver_obj;    // the receiver itself (proxy or class object)
    uint64_t          ret_handle;      // handle the guest assigned to an object result
    void**            backend_slot;    // per (class, selector) storage the backend may cache in, or NULL
    int               nargs;
    mtlcpp_val        args[MTLCPP_MAX_ARGS];
} mtlcpp_call;

// The transport. Fills *ret for non-void results. For an object result: ret->ptr, if set, is the
// object to return as is (e.g. retain returns its receiver); otherwise ret->data holds 1 if the call
// returned an object (bound to call->ret_handle, returned as a new proxy) and 0 for nil.
// Returns 0 on success.
typedef int (*mtlcpp_backend_fn)(const mtlcpp_call* call, mtlcpp_val* ret, void* ctx);
void mtlcpp_set_backend(mtlcpp_backend_fn fn, void* ctx);

// Proxies for host objects, tagged with the C++ class they were returned as.
const char* mtlcpp_intern(const char* s);
id          mtlcpp_proxy(uint64_t handle, const char* cxx_class);
id          mtlcpp_proxy_interned(uint64_t handle, const char* interned_cxx_class);
uint64_t    mtlcpp_handle(const void* obj);
uint64_t    mtlcpp_handle_resolved(const void* obj);  // also asks the host for an exported constant
const char* mtlcpp_class_of(const void* obj);
int         mtlcpp_proxy_ref(const void* obj, int delta);  // adjusts and returns the guest reference count
int         mtlcpp_proxy_release_nonfinal(const void* obj);  // decrements if refs > 1; returns 1 if handled
void        mtlcpp_proxy_free(const void* obj);            // after the last release
id          mtlcpp_proxy_lookup(uint64_t handle);          // the live proxy for a handle, or NULL
enum {
    MTLCPP_PROXY_HOST_BUF  = 1u << 0,  // Tier-2 host-backed MTLBuffer (outside PCI BAR)
    MTLCPP_PROXY_CPU_DIRTY = 1u << 1,  // guest shadow has CPU writes not yet flushed to host
    MTLCPP_PROXY_GPU_USED  = 1u << 2,  // host buffer may have been written by GPU since last CPU pull
};
void        mtlcpp_proxy_set_memory(const void* obj, void* p, uint64_t len);  // guest-mapped contents
void*       mtlcpp_proxy_memory(const void* obj, uint64_t* len);
void        mtlcpp_proxy_set_length(const void* obj, uint64_t len);
uint64_t    mtlcpp_proxy_length(const void* obj);
void        mtlcpp_proxy_set_flags(const void* obj, uint32_t flags);
uint32_t    mtlcpp_proxy_flags(const void* obj);
uint64_t    mtlcpp_new_handle(void);
// The proxy for a call's object result, tagged with the class the call returns.
const char* mtlcpp_result_class(const mtlcpp_call* c);
id          mtlcpp_result_proxy(const mtlcpp_call* c);
// One value the transport keeps per proxy (-1 until set): a command buffer's final status, a
// texture's pixel format.
void        mtlcpp_proxy_set_aux(const void* obj, int64_t value);
int64_t     mtlcpp_proxy_aux(const void* obj);

// Counters for performance work, printed at exit when MTLCPP_STATS is set.
typedef struct {
    uint64_t messages;    // objc_msgSend calls into the runtime
    uint64_t round_trips; // host queries (each waits for the host)
    double   dispatch_us; // time inside the runtime, host waits included
    double   query_us;    // time waiting for the host
} mtlcpp_stats_t;
extern mtlcpp_stats_t mtlcpp_stats;
extern int            mtlcpp_stats_on;
double                mtlcpp_now_us(void);

// The guest's default transport (virtio-gpu); used when no backend is set.
int mtlcpp_virtio_backend(const mtlcpp_call* call, mtlcpp_val* ret, void* ctx);

const mtlcpp_sig*    mtlcpp_lookup(const char* cxx_class, const char* selector, int is_class);
const mtlcpp_struct* mtlcpp_struct_info(const char* kind);  // "{n}" -> layout

void mtlcpp_dispatch(mtlcpp_regs* r);  // entered from the trampoline

#ifdef __cplusplus
}
#endif
