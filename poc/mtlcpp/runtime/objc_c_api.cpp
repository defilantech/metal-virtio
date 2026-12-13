// Objective-C C-ABI and libdispatch data shims for direct objc_msgSend clients
// (such as TensorFold's Zig Metal backend) on Linux arm64.
#include "mtlcpp_runtime.h"

#include <objc/message.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

struct MtlcppDispatchData {
    uint32_t             magic;
    std::vector<uint8_t> bytes;
};

constexpr uint32_t kDispatchDataMagic = 0x44444154u;  // "DDAT"

}  // namespace

extern "C" {

int mtlcpp_dispatch_data_bytes(const void* obj, const uint8_t** out_ptr, size_t* out_len) {
    if (!obj) return 0;
    const auto* d = static_cast<const MtlcppDispatchData*>(obj);
    if (d->magic != kDispatchDataMagic) return 0;
    *out_ptr = d->bytes.data();
    *out_len = d->bytes.size();
    return 1;
}

void* dispatch_data_create(const void* buffer, size_t size, void* /*queue*/, void* /*destructor*/) {
    auto* d = new MtlcppDispatchData();
    d->magic = kDispatchDataMagic;
    if (buffer && size > 0) {
        d->bytes.resize(size);
        memcpy(d->bytes.data(), buffer, size);
    }
    return d;
}

void dispatch_release(void* obj) {
    if (!obj) return;
    auto* d = static_cast<MtlcppDispatchData*>(obj);
    if (d->magic == kDispatchDataMagic) {
        d->magic = 0;
        delete d;
    }
}

Class objc_getClass(const char* name) {
    if (!name) return nullptr;
    // Skip private Apple Neural Engine classes so clients fall back to GPU cleanly.
    if (!strncmp(name, "_ANE", 4)) return nullptr;
    return objc_lookUpClass(name);
}

id objc_retain(id obj) {
    if (!obj) return nullptr;
    static SEL s = sel_registerName("retain");
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

void objc_release(id obj) {
    if (!obj) return;
    static SEL s = sel_registerName("release");
    ((void (*)(id, SEL))objc_msgSend)(obj, s);
}

void* objc_autoreleasePoolPush(void) {
    static Class cls = objc_lookUpClass("NSAutoreleasePool");
    static SEL   s_alloc = sel_registerName("alloc");
    static SEL   s_init = sel_registerName("init");
    id           p = ((id (*)(id, SEL))objc_msgSend)((id)cls, s_alloc);
    return (void*)((id (*)(id, SEL))objc_msgSend)(p, s_init);
}

void objc_autoreleasePoolPop(void* pool) {
    if (!pool) return;
    static SEL s_drain = sel_registerName("drain");
    ((void (*)(id, SEL))objc_msgSend)((id)pool, s_drain);
}

}  // extern "C"
