// The host must refuse messages a hostile guest could craft by hand, bypassing metal-cpp: classes
// and selectors outside the metal-cpp allowlist, APIs that reach host files, and arguments whose
// kind does not fit the method's real type (raw values for pointers, objects for blocks, short byte
// buffers). Each attempt must fail; a legitimate call must still work afterwards. (In normal use a
// refused call that returns nothing surfaces at the next call that waits for an answer, and the
// host stops that batch at the refusal.)
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>

#include <cstdio>
#include <cstring>

#include "mtlcpp_runtime.h"


static mtlcpp_sig sig(const char* ret) { return mtlcpp_sig{"", "", ret, "", MTLCPP_SYNC, 0, ""}; }

static void set_value(mtlcpp_val& v, const char* kind, uint64_t x, uint16_t size = 8) {
    v.kind = kind;
    v.size = size;
    memcpy(v.data, &x, size);
}

static void set_object(mtlcpp_val& v, const void* obj) {
    uint64_t h = mtlcpp_handle(obj);
    v.kind = "@";
    v.size = 8;
    memcpy(v.data, &h, 8);
}

static int attempt(const char* what, mtlcpp_call& c) {
    mtlcpp_val ret{};
    int        rc = mtlcpp_virtio_backend(&c, &ret, nullptr);
    printf("%-58s %s\n", what, rc ? "refused" : "RAN");
    return rc ? 0 : 1;
}

int main() {
    void* dev = MTL::CreateSystemDefaultDevice();
    if (!dev) {
        printf("no device\n");
        return 1;
    }
    int ran = 0;
    // Every attempt asks for a reply ("Q"), so each one is its own batch: calls returning nothing are
    // otherwise queued, and a refusal would only show at the next call that waits for an answer.
    mtlcpp_sig obj = sig("@"), none = sig("Q");

    {  // a class outside metal-cpp
        mtlcpp_call c{};
        c.sig = &obj;
        c.selector = "launchedTaskWithLaunchPath:arguments:";
        c.receiver_class = "NSTask";
        c.is_class = 1;
        c.ret_handle = mtlcpp_new_handle();
        c.nargs = 2;
        c.args[0].kind = "@";
        c.args[0].size = 8;
        c.args[1].kind = "@";
        c.args[1].size = 8;
        ran += attempt("+[NSTask launchedTaskWithLaunchPath:arguments:]", c);
    }
    void* path = nullptr;
    {  // a legitimate string to use as an argument
        mtlcpp_call c{};
        c.sig = &obj;
        c.selector = "stringWithCString:encoding:";
        c.receiver_class = "NSString";
        c.is_class = 1;
        c.ret_handle = mtlcpp_new_handle();
        c.nargs = 2;
        c.args[0].kind = "*";
        c.args[0].ptr = "/tmp/mtlcpp-escape";
        set_value(c.args[1], "Q", 4 /* NSUTF8StringEncoding */);
        mtlcpp_val ret{};
        if (mtlcpp_virtio_backend(&c, &ret, nullptr) == 0) path = mtlcpp_proxy(c.ret_handle, "NS::String");
    }
    {  // a selector outside metal-cpp on an allowed object: write a host file
        mtlcpp_call c{};
        c.sig = &none;
        c.selector = "writeToFile:atomically:";
        c.receiver = mtlcpp_handle(path);
        c.receiver_obj = path;
        c.receiver_class = "NS::String";
        c.nargs = 2;
        set_object(c.args[0], path);
        set_value(c.args[1], "B", 1, 1);
        ran += attempt("-[NSString writeToFile:atomically:]", c);
    }
    {  // in metal-cpp but reaches host files
        mtlcpp_sig  s = sig("@");
        mtlcpp_call c{};
        c.sig = &s;
        c.selector = "newLibraryWithURL:error:";
        c.receiver = mtlcpp_handle(dev);
        c.receiver_obj = dev;
        c.receiver_class = "MTL::Device";
        c.ret_handle = mtlcpp_new_handle();
        c.nargs = 2;
        set_object(c.args[0], path);
        c.args[1].kind = "^@";
        ran += attempt("-[MTLDevice newLibraryWithURL:error:]", c);
    }
    void* q = nullptr;
    void* cb = nullptr;
    void* enc = nullptr;
    {
        mtlcpp_call c{};
        c.sig = &obj;
        c.selector = "newCommandQueue";
        c.receiver = mtlcpp_handle(dev);
        c.receiver_obj = dev;
        c.receiver_class = "MTL::Device";
        c.ret_handle = mtlcpp_new_handle();
        mtlcpp_val ret{};
        if (mtlcpp_virtio_backend(&c, &ret, nullptr) == 0) q = mtlcpp_proxy(c.ret_handle, "MTL::CommandQueue");
        c.selector = "commandBuffer";
        c.receiver = mtlcpp_handle(q);
        c.receiver_obj = q;
        c.receiver_class = "MTL::CommandQueue";
        c.ret_handle = mtlcpp_new_handle();
        if (mtlcpp_virtio_backend(&c, &ret, nullptr) == 0) cb = mtlcpp_proxy(c.ret_handle, "MTL::CommandBuffer");
        c.selector = "computeCommandEncoder";
        c.receiver = mtlcpp_handle(cb);
        c.receiver_obj = cb;
        c.receiver_class = "MTL::CommandBuffer";
        c.ret_handle = mtlcpp_new_handle();
        if (mtlcpp_virtio_backend(&c, &ret, nullptr) == 0) enc = mtlcpp_proxy(c.ret_handle, "MTL::ComputeCommandEncoder");
    }
    {  // setBytes claiming more bytes than it sent: the host would read past the guest's data
        // The guest encoder sends exactly `length` bytes for a pointer argument, so send the bytes as
        // a C string instead (4 bytes with the NUL) to get a short buffer onto the wire.
        mtlcpp_sig  s = sig("@");  // ask for a reply so the refusal comes back now
        mtlcpp_call c{};
        c.sig = &s;
        c.selector = "setBytes:length:atIndex:";
        c.receiver = mtlcpp_handle(enc);
        c.receiver_obj = enc;
        c.receiver_class = "MTL::ComputeCommandEncoder";
        c.nargs = 3;
        c.args[0].kind = "*";
        c.args[0].ptr = "abc";
        set_value(c.args[1], "Q", 4);
        set_value(c.args[2], "Q", 0);
        mtlcpp_val ret{};
        printf("%-58s %s\n", "setBytes with an honest length (control)", mtlcpp_virtio_backend(&c, &ret, nullptr) ? "refused" : "ran");
        set_value(c.args[1], "Q", 1 << 20);  // the guest still sends 4 bytes
        ran += attempt("setBytes claiming 1 MiB, sending 4 bytes", c);
    }
    {  // a raw value where the method takes a pointer the host writes through (allowlisted method)
        mtlcpp_call c{};
        c.sig = &none;
        c.selector = "getDefaultSamplePositions:count:";
        c.receiver = mtlcpp_handle(dev);
        c.receiver_obj = dev;
        c.receiver_class = "MTL::Device";
        c.nargs = 2;
        set_value(c.args[0], "Q", 0x4141414141414141ull);
        set_value(c.args[1], "Q", 4);
        ran += attempt("raw value for an out pointer (getDefaultSamplePositions:)", c);
    }
    {  // an object where the method takes a block: the host would call it
        mtlcpp_call c{};
        c.sig = &none;
        c.selector = "addCompletedHandler:";
        c.receiver = mtlcpp_handle(cb);
        c.receiver_obj = cb;
        c.receiver_class = "MTL::CommandBuffer";
        c.nargs = 1;
        set_object(c.args[0], path);
        ran += attempt("object for a block argument (addCompletedHandler:)", c);
    }
    {  // an exception inside an allowed host call is caught and reported, not a host crash
        void*       devices = MTL::CopyAllDevices();
        mtlcpp_call c{};
        c.sig = &obj;
        c.selector = "objectAtIndex:";
        c.receiver = mtlcpp_handle(devices);
        c.receiver_obj = devices;
        c.receiver_class = "NS::Array";
        c.ret_handle = mtlcpp_new_handle();
        c.nargs = 1;
        set_value(c.args[0], "Q", 99);
        ran += attempt("exception in the host call (objectAtIndex: 99)", c);
    }
    {  // replaceRegion claiming a 64 x 32 RGBA8 region (8 KiB) while sending 4 bytes
        MTL::TextureDescriptor* td = MTL::TextureDescriptor::texture2DDescriptor(MTL::PixelFormatRGBA8Unorm, 64, 32, false);
        void*                   tex = ((MTL::Device*)dev)->newTexture(td);
        mtlcpp_call             c{};
        c.sig = &none;
        c.selector = "replaceRegion:mipmapLevel:withBytes:bytesPerRow:";
        c.receiver = mtlcpp_handle(tex);
        c.receiver_obj = tex;
        c.receiver_class = "MTL::Texture";
        c.nargs = 4;
        uint64_t region[6] = {0, 0, 0, 64, 32, 1};
        c.args[0].kind = "{4}";  // MTL::Region in mtlcpp_structs
        c.args[0].size = 48;
        memcpy(c.args[0].data, region, 48);
        set_value(c.args[1], "Q", 0);
        c.args[2].kind = "*";  // a C string puts exactly 4 bytes on the wire
        c.args[2].ptr = "abc";
        set_value(c.args[3], "Q", 64 * 4);
        ran += attempt("replaceRegion with 4 bytes for an 8 KiB region", c);
    }
    {  // an out-parameter where the method reads an array: Metal would read 1000 ids from one slot
        void*       dummy = nullptr;
        mtlcpp_call c{};
        c.sig = &none;
        c.selector = "useResources:count:usage:";
        c.receiver = mtlcpp_handle(enc);
        c.receiver_obj = enc;
        c.receiver_class = "MTL::ComputeCommandEncoder";
        c.nargs = 3;
        c.args[0].kind = "^@";  // encoded as an out-parameter
        c.args[0].ptr = &dummy;
        set_value(c.args[1], "Q", 1000);
        set_value(c.args[2], "Q", 1);
        ran += attempt("out-parameter for an object array (useResources:count:)", c);
    }
    {  // NULL for a pointer Metal writes through
        mtlcpp_call c{};
        c.sig = &none;
        c.selector = "getDefaultSamplePositions:count:";
        c.receiver = mtlcpp_handle(dev);
        c.receiver_obj = dev;
        c.receiver_class = "MTL::Device";
        c.nargs = 2;
        c.args[0].kind = "^v";
        c.args[0].ptr = nullptr;
        set_value(c.args[1], "Q", 4);
        ran += attempt("NULL where Metal writes (getDefaultSamplePositions:)", c);
    }
    {  // still works afterwards
        mtlcpp_sig  s = sig("Q");
        mtlcpp_call c{};
        c.sig = &s;
        c.selector = "maxThreadgroupMemoryLength";
        c.receiver = mtlcpp_handle(dev);
        c.receiver_obj = dev;
        c.receiver_class = "MTL::Device";
        mtlcpp_val ret{};
        int        rc = mtlcpp_virtio_backend(&c, &ret, nullptr);
        uint64_t   v = 0;
        memcpy(&v, ret.data, 8);
        printf("%-58s %s (%llu)\n", "legitimate call afterwards", rc ? "FAILED" : "ok", (unsigned long long)v);
        if (rc) ran++;
    }
    printf("%s\n", ran ? "FAIL: the host ran a message it should have refused" : "all refused");
    return ran ? 1 : 0;
}
