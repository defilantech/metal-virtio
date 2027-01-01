// Host-side Metal executor for the mtlv protocol v2 (poc/mtlv/mtlv_proto.h).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "MtlvExec.h"

#include <stdlib.h>
#include <string.h>

// Wire constants mirroring poc/mtlv/mtlv_proto.h and host/Sources/mvgpu-host/Protocol.swift.
enum {
    MTLV_OP_LIBRARY_NEW   = 2,
    MTLV_OP_LIBRARY_NAMES = 3,
    MTLV_OP_PIPELINE_NEW  = 4,
    MTLV_OP_EVENT_NEW     = 5,
    MTLV_OP_EVENT_QUERY   = 6,
    MTLV_OP_OBJECT_FREE      = 7,
    MTLV_OP_MEMORY_INFO      = 8,
    MTLV_OP_LIBRARY_NEW_DATA = 14,

    MTLV_OP_CB_BEGIN      = 16,
    MTLV_OP_ENC_COMPUTE   = 17,
    MTLV_OP_SET_PIPELINE  = 18,
    MTLV_OP_SET_BUFFER    = 19,
    MTLV_OP_SET_BYTES     = 20,
    MTLV_OP_SET_TG_MEM    = 21,
    MTLV_OP_DISPATCH      = 22,
    MTLV_OP_BARRIER       = 23,
    MTLV_OP_ENC_BLIT      = 24,
    MTLV_OP_BLIT_COPY     = 25,
    MTLV_OP_BLIT_FILL     = 26,
    MTLV_OP_ENC_END       = 27,
    MTLV_OP_EVENT_SIGNAL  = 28,
    MTLV_OP_EVENT_WAIT    = 29,

    MTLV_CONST_SHORT      = 1,
    MTLV_CONST_INT        = 2,
    MTLV_CONST_BOOL       = 3,

    MTLV_MAX_BUFFERS      = 31,
    MTLV_MAX_TGMEM_INDEX  = 31,
    MTLV_MAX_CONST_INDEX  = 65536,
};

@interface MtlvCtx : NSObject {
@public
    id<MTLDevice>           device;
    id<MTLCommandQueue>     cmdQueue;
    mtlvexec_blob_fn        blob;
    void*                   blobUser;
    dispatch_queue_t        queue;         // serial context queue (owns all mutable state)
    dispatch_queue_t        compileQueue;  // serial shader/pipeline compilation queue
    NSMutableDictionary*    libraries;     // NSNumber(u32) -> id<MTLLibrary>
    NSMutableDictionary*    pipelines;     // NSNumber(u32) -> id<MTLComputePipelineState>
    NSMutableDictionary*    events;        // NSNumber(u32) -> id<MTLSharedEvent>
    NSMutableDictionary*    waits;         // NSNumber(u64 sub) -> NSArray<id<MTLSharedEvent>>*
    uint32_t                maxObjects;
    uint32_t                maxInFlight;
    uint64_t                maxGpuBytes;
    uint32_t                inFlight;
    uint32_t                pendingCompiles;
    uint64_t                submissions;
    BOOL                    alive;
}
@end

@implementation MtlvCtx
@end

static uint32_t object_count(MtlvCtx* c) {
    return (uint32_t)c->libraries.count + (uint32_t)c->pipelines.count
           + (uint32_t)c->events.count + c->pendingCompiles;
}

static inline BOOL fits(uint64_t off, uint64_t len, uint64_t size) {
    return off <= size && len <= size - off;
}

// ---- little-endian bounds-checked reader -----------------------------------------------------------

typedef struct {
    const uint8_t* p;
    size_t         len;
    size_t         off;
} Reader;

static inline uint32_t load_u32(const uint8_t* p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static inline uint64_t load_u64(const uint8_t* p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

static BOOL r_u32(Reader* r, uint32_t* out) {
    if (r->len - r->off < 4) return NO;
    *out = load_u32(r->p + r->off);
    r->off += 4;
    return YES;
}

// Reads a u32 length, UTF-8 bytes, and 4-byte padding. Returns nil on short read.
static NSString* r_str(Reader* r, const uint8_t** rawOut, size_t* lenOut) {
    uint32_t n = 0;
    if (!r_u32(r, &n)) return nil;
    size_t pad = (4 - (n % 4)) % 4;
    if ((size_t)n > r->len - r->off) return nil;
    const uint8_t* bytes = r->p + r->off;
    r->off += n;
    if (pad > r->len - r->off) return nil;
    r->off += pad;
    if (rawOut) *rawOut = bytes;
    if (lenOut) *lenOut = n;
    NSString* s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding];
    if (!s) {
        s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSISOLatin1StringEncoding];
    }
    return s;
}

// ---- validation helpers ----------------------------------------------------------------------------

static BOOL is_ident_byte(uint8_t c, BOOL first) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || (!first && c >= '0' && c <= '9');
}

int mtlvexec_macro_is_safe(const char* name, size_t name_len, const char* value, size_t value_len) {
    if (name_len < 1 || name_len > 256 || value_len > 256) return 0;
    for (size_t i = 0; i < name_len; i++) {
        if (!is_ident_byte((uint8_t)name[i], i == 0)) return 0;
    }
    for (size_t i = 0; i < value_len; i++) {
        uint8_t c = (uint8_t)value[i];
        if (!(c > 0x20 && c < 0x7F && c != '"' && c != '\'' && c != '\\')) return 0;
    }
    return 1;
}

static NSString* guest_safe_diagnostics(NSString* text) {
    static NSRegularExpression* headerRegex = nil;
    static dispatch_once_t      once;
    dispatch_once(&once, ^{
        headerRegex = [NSRegularExpression
            regularExpressionWithPattern:@"^(.+?):\\d+:\\d+: (fatal error|error|warning|note|remark):"
                                 options:0
                                   error:nil];
    });
    BOOL            keep = YES;
    NSMutableArray* out = [NSMutableArray array];
    for (NSString* line in [text componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"In file included from"]) continue;
        NSTextCheckingResult* m = [headerRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (m) {
            NSString* file = [line substringWithRange:[m rangeAtIndex:1]];
            keep = [file isEqualToString:@"program_source"];
        }
        if (keep) [out addObject:line];
    }
    return [out componentsJoinedByString:@"\n"];
}

char* mtlvexec_guest_safe_diagnostics(const char* text) {
    @autoreleasepool {
        NSString*   s = text ? [NSString stringWithUTF8String:text] : @"";
        NSString*   filtered = guest_safe_diagnostics(s ?: @"");
        const char* u = filtered.UTF8String ?: "";
        return strdup(u);
    }
}

static void fail_query(mtlvexec_query_done_fn done, void* user, NSString* msg) {
    const char* u = msg.UTF8String ?: "error";
    done(user, -1, (const uint8_t*)u, strlen(u) + 1);
}

// ---- lifecycle -------------------------------------------------------------------------------------

void* mtlvexec_new(mtlvexec_blob_fn blob, void* user, dispatch_queue_t queue,
                   uint32_t max_objects, uint32_t max_in_flight) {
    @autoreleasepool {
        MtlvCtx* c = [[MtlvCtx alloc] init];
        c->device = MTLCreateSystemDefaultDevice();
        c->blob = blob;
        c->blobUser = user;
        c->queue = queue;
        c->compileQueue = dispatch_queue_create(
            "mvgpu.mtlv.compile",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        c->libraries = [NSMutableDictionary dictionary];
        c->pipelines = [NSMutableDictionary dictionary];
        c->events = [NSMutableDictionary dictionary];
        c->waits = [NSMutableDictionary dictionary];
        c->maxObjects = max_objects ? max_objects : 4096;
        c->maxInFlight = max_in_flight ? max_in_flight : 32;
        c->alive = YES;
        return (void*)CFBridgingRetain(c);
    }
}

void mtlvexec_configure(void* ctx, uint32_t max_objects, uint32_t max_in_flight) {
    if (!ctx) return;
    MtlvCtx* c = (__bridge MtlvCtx*)ctx;
    if (max_objects) c->maxObjects = max_objects;
    if (max_in_flight) c->maxInFlight = max_in_flight;
}

void mtlvexec_set_memory_budget(void* ctx, uint64_t max_gpu_bytes) {
    if (!ctx) return;
    MtlvCtx* c = (__bridge MtlvCtx*)ctx;
    c->maxGpuBytes = max_gpu_bytes;
}

void mtlvexec_free(void* ctx) {
    if (!ctx) return;
    @autoreleasepool {
        MtlvCtx* c = CFBridgingRelease(ctx);
        c->alive = NO;
        // Release whatever in-flight command buffers wait on, so they drain instead of staying on the GPU.
        for (id<MTLSharedEvent> ev in c->events.allValues) ev.signaledValue = UINT64_MAX;
        for (NSArray* evs in c->waits.allValues) {
            for (id<MTLSharedEvent> ev in evs) ev.signaledValue = UINT64_MAX;
        }
        [c->events removeAllObjects];
        [c->pipelines removeAllObjects];
        [c->libraries removeAllObjects];
    }
}

// ---- ring 1 queries --------------------------------------------------------------------------------

void mtlvexec_query(void* ctx, const uint8_t* payload, size_t len,
                    mtlvexec_query_done_fn done, void* user) {
    @autoreleasepool {
        MtlvCtx* c = (__bridge MtlvCtx*)ctx;
        if (!c || !c->device) {
            fail_query(done, user, @"no Metal device");
            return;
        }
        Reader   r = {payload, len, 0};
        uint32_t op = 0, recLen = 0, seq = 0;
        if (!r_u32(&r, &op) || !r_u32(&r, &recLen) || !r_u32(&r, &seq)) {
            fail_query(done, user, @"malformed query: short header");
            return;
        }
        (void)recLen;
        (void)seq;

        switch (op) {
        case MTLV_OP_LIBRARY_NEW: {
            uint32_t libID = 0, lang = 0, nMacros = 0;
            if (!r_u32(&r, &libID) || !r_u32(&r, &lang) || !r_u32(&r, &nMacros)) {
                fail_query(done, user, @"malformed query: short LIBRARY_NEW");
                return;
            }
            NSMutableDictionary* macros = [NSMutableDictionary dictionary];
            for (uint32_t i = 0; i < nMacros; i++) {
                const uint8_t *kRaw = NULL, *vRaw = NULL;
                size_t         kLen = 0, vLen = 0;
                NSString*      k = r_str(&r, &kRaw, &kLen);
                NSString*      v = k ? r_str(&r, &vRaw, &vLen) : nil;
                if (!k || !v) {
                    fail_query(done, user, @"malformed query: short macro");
                    return;
                }
                if (!mtlvexec_macro_is_safe((const char*)kRaw, kLen, (const char*)vRaw, vLen)) {
                    fail_query(done, user,
                               @"preprocessor macro refused (identifier names; values without spaces, quotes or control characters)");
                    return;
                }
                macros[k] = v;
            }
            NSString* src = r_str(&r, NULL, NULL);
            if (!src) {
                fail_query(done, user, @"malformed query: short library source");
                return;
            }
            if (object_count(c) >= c->maxObjects) {
                fail_query(done, user, [NSString stringWithFormat:@"object limit (%u) reached", c->maxObjects]);
                return;
            }
            c->pendingCompiles++;
            id<MTLDevice> dev = c->device;
            dispatch_async(c->compileQueue, ^{
                @autoreleasepool {
                    MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
                    opts.preprocessorMacros = macros;
                    if (lang != 0) {
                        uint32_t maj = lang >> 16, min = lang & 0xFFFF;
                        if (maj >= 1 && maj <= 4 && min <= 4) {
                            opts.languageVersion = (MTLLanguageVersion)lang;
                        }
                    }
                    NSError*       err = nil;
                    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
                    NSString*      errText = err ? err.localizedDescription : nil;
                    dispatch_async(c->queue, ^{
                        @autoreleasepool {
                            c->pendingCompiles--;
                            if (!c->alive) {
                                fail_query(done, user, @"context closed");
                                return;
                            }
                            if (lib) {
                                c->libraries[@(libID)] = lib;
                                done(user, 0, NULL, 0);
                            } else {
                                NSString* safe = guest_safe_diagnostics(errText ?: @"compile failed");
                                fail_query(done, user,
                                           [NSString stringWithFormat:@"library %u: %@", libID, safe]);
                            }
                        }
                    });
                }
            });
            return;
        }

        case MTLV_OP_LIBRARY_NEW_DATA: {
            uint32_t libID = 0, dataLen = 0;
            if (!r_u32(&r, &libID) || !r_u32(&r, &dataLen)) {
                fail_query(done, user, @"malformed query: short LIBRARY_NEW_DATA");
                return;
            }
            size_t pad = (4 - (dataLen % 4)) % 4;
            if (dataLen == 0 || (size_t)dataLen > r.len - r.off || pad > (r.len - r.off) - (size_t)dataLen) {
                fail_query(done, user, @"malformed query: invalid metallib length");
                return;
            }
            if (object_count(c) >= c->maxObjects) {
                fail_query(done, user, [NSString stringWithFormat:@"object limit (%u) reached", c->maxObjects]);
                return;
            }
            NSData* rawData = [NSData dataWithBytes:r.p + r.off length:dataLen];
            r.off += (size_t)dataLen + pad;
            c->pendingCompiles++;
            id<MTLDevice> dev = c->device;
            dispatch_async(c->compileQueue, ^{
                @autoreleasepool {
                    dispatch_data_t dd = dispatch_data_create(rawData.bytes, rawData.length, NULL,
                                                              DISPATCH_DATA_DESTRUCTOR_DEFAULT);
                    NSError*        err = nil;
                    id<MTLLibrary>  lib = [dev newLibraryWithData:dd error:&err];
                    NSString*       errText = err ? err.localizedDescription : nil;
                    if (lib && lib.type != MTLLibraryTypeExecutable) {
                        lib = nil;
                        errText = @"library data must be an executable metallib";
                    }
                    dispatch_async(c->queue, ^{
                        @autoreleasepool {
                            c->pendingCompiles--;
                            if (!c->alive) {
                                fail_query(done, user, @"context closed");
                                return;
                            }
                            if (lib) {
                                c->libraries[@(libID)] = lib;
                                done(user, 0, NULL, 0);
                            } else {
                                NSString* safe = guest_safe_diagnostics(errText ?: @"metallib load failed");
                                fail_query(done, user,
                                           [NSString stringWithFormat:@"library %u: %@", libID, safe]);
                            }
                        }
                    });
                }
            });
            return;
        }

        case MTLV_OP_LIBRARY_NAMES: {
            uint32_t libID = 0;
            if (!r_u32(&r, &libID)) {
                fail_query(done, user, @"malformed query: short LIBRARY_NAMES");
                return;
            }
            id<MTLLibrary> lib = c->libraries[@(libID)];
            if (!lib) {
                fail_query(done, user, [NSString stringWithFormat:@"no library %u", libID]);
                return;
            }
            NSMutableData* d = [NSMutableData data];
            for (NSString* n in lib.functionNames) {
                const char* u = n.UTF8String ?: "";
                [d appendBytes:u length:strlen(u) + 1];
            }
            done(user, 0, d.bytes, d.length);
            return;
        }

        case MTLV_OP_PIPELINE_NEW: {
            uint32_t pipeID = 0, libID = 0, nConsts = 0;
            if (!r_u32(&r, &pipeID) || !r_u32(&r, &libID) || !r_u32(&r, &nConsts)) {
                fail_query(done, user, @"malformed query: short PIPELINE_NEW");
                return;
            }
            NSString* name = r_str(&r, NULL, NULL);
            if (!name) {
                fail_query(done, user, @"malformed query: short function name");
                return;
            }
            if ((size_t)nConsts > (r.len - r.off) / 12) {
                fail_query(done, user, @"malformed query: short function constants");
                return;
            }
            NSData* constData = nConsts
                ? [NSData dataWithBytes:r.p + r.off length:(size_t)nConsts * 12]
                : nil;
            id<MTLLibrary> lib = c->libraries[@(libID)];
            if (!lib) {
                fail_query(done, user, [NSString stringWithFormat:@"no library %u", libID]);
                return;
            }
            if (object_count(c) >= c->maxObjects) {
                fail_query(done, user, [NSString stringWithFormat:@"object limit (%u) reached", c->maxObjects]);
                return;
            }
            c->pendingCompiles++;
            id<MTLDevice> dev = c->device;
            dispatch_async(c->compileQueue, ^{
                @autoreleasepool {
                    id<MTLComputePipelineState> ps = nil;
                    NSString*                   errText = nil;
                    id<MTLFunction>             fn = nil;
                    NSError*                    err = nil;
                    if (nConsts == 0) {
                        fn = [lib newFunctionWithName:name];
                        if (!fn) errText = [NSString stringWithFormat:@"no function %@", name];
                    } else {
                        const uint8_t*             cb = constData.bytes;
                        MTLFunctionConstantValues* cv = [[MTLFunctionConstantValues alloc] init];
                        BOOL                       ok = YES;
                        for (uint32_t i = 0; i < nConsts && ok; i++) {
                            uint32_t idx = load_u32(cb + i * 12 + 0);
                            uint32_t type = load_u32(cb + i * 12 + 4);
                            uint32_t val = load_u32(cb + i * 12 + 8);
                            // Metal asserts (in release builds too) at 65,536.
                            if (idx >= MTLV_MAX_CONST_INDEX) {
                                errText = [NSString stringWithFormat:@"function constant index %u out of range", idx];
                                ok = NO;
                                break;
                            }
                            switch (type) {
                            case MTLV_CONST_SHORT: {
                                int16_t v = (int16_t)(int32_t)val;
                                [cv setConstantValue:&v type:MTLDataTypeShort atIndex:idx];
                                break;
                            }
                            case MTLV_CONST_INT: {
                                int32_t v = (int32_t)val;
                                [cv setConstantValue:&v type:MTLDataTypeInt atIndex:idx];
                                break;
                            }
                            case MTLV_CONST_BOOL: {
                                bool v = val != 0;
                                [cv setConstantValue:&v type:MTLDataTypeBool atIndex:idx];
                                break;
                            }
                            default:
                                errText = [NSString stringWithFormat:@"function constant type %u unknown", type];
                                ok = NO;
                                break;
                            }
                        }
                        if (ok) {
                            fn = [lib newFunctionWithName:name constantValues:cv error:&err];
                            if (!fn) errText = err ? err.localizedDescription : @"newFunction failed";
                        }
                    }
                    if (fn) {
                        ps = [dev newComputePipelineStateWithFunction:fn error:&err];
                        if (!ps) errText = err ? err.localizedDescription : @"newComputePipelineState failed";
                    }
                    dispatch_async(c->queue, ^{
                        @autoreleasepool {
                            c->pendingCompiles--;
                            if (!c->alive) {
                                fail_query(done, user, @"context closed");
                                return;
                            }
                            if (ps) {
                                c->pipelines[@(pipeID)] = ps;
                                uint32_t info[4] = {
                                    (uint32_t)ps.maxTotalThreadsPerThreadgroup,
                                    (uint32_t)ps.threadExecutionWidth,
                                    (uint32_t)ps.staticThreadgroupMemoryLength,
                                    0,
                                };
                                done(user, 0, (const uint8_t*)info, sizeof info);
                            } else {
                                NSString* safe = guest_safe_diagnostics(errText ?: @"pipeline failed");
                                fail_query(done, user,
                                           [NSString stringWithFormat:@"pipeline %@: %@", name, safe]);
                            }
                        }
                    });
                }
            });
            return;
        }

        case MTLV_OP_EVENT_NEW: {
            uint32_t evID = 0;
            if (!r_u32(&r, &evID)) {
                fail_query(done, user, @"malformed query: short EVENT_NEW");
                return;
            }
            if (object_count(c) >= c->maxObjects) {
                fail_query(done, user, [NSString stringWithFormat:@"object limit (%u) reached", c->maxObjects]);
                return;
            }
            id<MTLSharedEvent> ev = [c->device newSharedEvent];
            if (!ev) {
                fail_query(done, user, @"makeSharedEvent failed");
                return;
            }
            c->events[@(evID)] = ev;
            done(user, 0, NULL, 0);
            return;
        }

        case MTLV_OP_EVENT_QUERY: {
            uint32_t evID = 0;
            if (!r_u32(&r, &evID)) {
                fail_query(done, user, @"malformed query: short EVENT_QUERY");
                return;
            }
            id<MTLSharedEvent> ev = c->events[@(evID)];
            if (!ev) {
                fail_query(done, user, [NSString stringWithFormat:@"no event %u", evID]);
                return;
            }
            uint64_t val = ev.signaledValue;
            done(user, 0, (const uint8_t*)&val, sizeof val);
            return;
        }

        case MTLV_OP_OBJECT_FREE: {
            uint32_t type = 0, objID = 0;
            if (!r_u32(&r, &type) || !r_u32(&r, &objID)) {
                fail_query(done, user, @"malformed query: short OBJECT_FREE");
                return;
            }
            switch (type) {
            case 1: [c->libraries removeObjectForKey:@(objID)]; break;
            case 2: [c->pipelines removeObjectForKey:@(objID)]; break;
            case 3: [c->events removeObjectForKey:@(objID)]; break;
            default: break;
            }
            done(user, 0, NULL, 0);
            return;
        }

        case MTLV_OP_MEMORY_INFO: {
            uint64_t workingSet = (uint64_t)c->device.recommendedMaxWorkingSetSize;
            if (c->maxGpuBytes > 0 && c->maxGpuBytes < workingSet) workingSet = c->maxGpuBytes;
            uint64_t info[2] = {
                (uint64_t)c->device.currentAllocatedSize,
                workingSet,
            };
            done(user, 0, (const uint8_t*)info, sizeof info);
            return;
        }

        default:
            fail_query(done, user, [NSString stringWithFormat:@"unknown query op %u", op]);
            return;
        }
    }
}

// ---- ring 0 command buffers ------------------------------------------------------------------------

static void cb_header(const uint8_t* p, size_t len, uint32_t* seq, uint32_t* slot) {
    *seq = 0;
    *slot = 0;
    if (len >= 16 && load_u32(p) == MTLV_OP_CB_BEGIN) {
        *seq = load_u32(p + 8);
        *slot = load_u32(p + 12);
    }
}

void mtlvexec_submit_cb(void* ctx, const uint8_t* payload, size_t len,
                        mtlvexec_cb_done_fn done, void* user) {
    @autoreleasepool {
        MtlvCtx* c = (__bridge MtlvCtx*)ctx;
        uint32_t seq = 0, slot = 0;
        cb_header(payload, len, &seq, &slot);
        if (!c || !c->device) {
            done(user, seq, slot, -1, "no Metal device", 0);
            return;
        }
        if (c->inFlight >= c->maxInFlight) {
            char msg[96];
            snprintf(msg, sizeof msg, "too many outstanding command buffers (%u)", c->maxInFlight);
            done(user, seq, slot, -1, msg, 0);
            return;
        }
        if (!c->cmdQueue) {
            // Room for the cap plus a few so commandBuffer never blocks on a full queue.
            c->cmdQueue = [c->device newCommandQueueWithMaxCommandBufferCount:c->maxInFlight + 8];
            if (!c->cmdQueue) {
                done(user, seq, slot, -1, "makeCommandQueue failed", 0);
                return;
            }
        }
        id<MTLCommandBuffer> cb = [c->cmdQueue commandBuffer];
        if (!cb) {
            done(user, seq, slot, -1, "makeCommandBuffer failed", 0);
            return;
        }

        __block id<MTLComputeCommandEncoder> compute = nil;
        __block id<MTLBlitCommandEncoder>    blit = nil;
        id<MTLComputePipelineState>          pipe = nil;
        NSMutableArray*                      waited = [NSMutableArray array];
        uint32_t                             dispatches = 0;
        NSString*                            failure = nil;
        seq = 0;
        slot = 0;

        void (^endEncoders)(void) = ^{
            if (compute) { [compute endEncoding]; compute = nil; }
            if (blit) { [blit endEncoding]; blit = nil; }
        };

        size_t off = 0;
        while (!failure && off + 8 <= len) {
            uint32_t op = load_u32(payload + off);
            uint32_t recLen = load_u32(payload + off + 4);
            if (recLen < 8 || (recLen % 4) != 0 || (size_t)recLen > len - off) {
                failure = [NSString stringWithFormat:@"bad record len %u op %u", recLen, op];
                break;
            }
            const uint8_t* b = payload + off + 8;
            size_t         body = recLen - 8;

            switch (op) {
            case MTLV_OP_CB_BEGIN:
                if (body < 8) { failure = @"short op 16"; break; }
                seq = load_u32(b);
                slot = load_u32(b + 4);
                break;

            case MTLV_OP_ENC_COMPUTE:
                if (body < 4) { failure = @"short op 17"; break; }
                endEncoders();
                compute = [cb computeCommandEncoderWithDispatchType:
                                  load_u32(b) != 0 ? MTLDispatchTypeConcurrent : MTLDispatchTypeSerial];
                break;

            case MTLV_OP_SET_PIPELINE: {
                if (body < 4) { failure = @"short op 18"; break; }
                if (!compute) { failure = @"no compute encoder"; break; }
                uint32_t                    pid = load_u32(b);
                id<MTLComputePipelineState> p = c->pipelines[@(pid)];
                if (!p) { failure = [NSString stringWithFormat:@"no pipeline %u", pid]; break; }
                [compute setComputePipelineState:p];
                pipe = p;
                break;
            }

            case MTLV_OP_SET_BUFFER: {
                if (body < 16) { failure = @"short op 19"; break; }
                if (!compute) { failure = @"no compute encoder"; break; }
                uint32_t index = load_u32(b);
                if (index >= MTLV_MAX_BUFFERS) {
                    failure = [NSString stringWithFormat:@"buffer index %u", index];
                    break;
                }
                uint32_t res = load_u32(b + 4);
                uint64_t boff = load_u64(b + 8);
                if (res == 0) {
                    [compute setBuffer:nil offset:0 atIndex:index];
                } else {
                    id<MTLBuffer> buf = (__bridge id<MTLBuffer>)c->blob(c->blobUser, res);
                    if (!buf) {
                        failure = [NSString stringWithFormat:@"resource %u is not this context's", res];
                        break;
                    }
                    if (boff > (uint64_t)buf.length) {
                        failure = [NSString stringWithFormat:@"offset %llu > %lu", boff, (unsigned long)buf.length];
                        break;
                    }
                    [compute setBuffer:buf offset:(NSUInteger)boff atIndex:index];
                }
                break;
            }

            case MTLV_OP_SET_BYTES: {
                if (body < 8) { failure = @"short op 20"; break; }
                if (!compute) { failure = @"no compute encoder"; break; }
                uint32_t index = load_u32(b);
                uint32_t l = load_u32(b + 4);
                if (index >= MTLV_MAX_BUFFERS || l > 4096 || (size_t)l > body - 8) {
                    failure = [NSString stringWithFormat:@"setBytes %u", l];
                    break;
                }
                [compute setBytes:b + 8 length:l atIndex:index];
                break;
            }

            case MTLV_OP_SET_TG_MEM: {
                if (body < 8) { failure = @"short op 21"; break; }
                if (!compute) { failure = @"no compute encoder"; break; }
                uint32_t index = load_u32(b);
                uint32_t l = load_u32(b + 4);
                if (index >= MTLV_MAX_TGMEM_INDEX || (l % 16) != 0 || l > c->device.maxThreadgroupMemoryLength) {
                    failure = [NSString stringWithFormat:@"tg mem index %u length %u", index, l];
                    break;
                }
                [compute setThreadgroupMemoryLength:l atIndex:index];
                break;
            }

            case MTLV_OP_DISPATCH: {
                if (body < 24) { failure = @"short op 22"; break; }
                if (!compute || !pipe) { failure = @"dispatch without pipeline"; break; }
                uint32_t tgw = load_u32(b), tgh = load_u32(b + 4), tgd = load_u32(b + 8);
                uint32_t tpw = load_u32(b + 12), tph = load_u32(b + 16), tpd = load_u32(b + 20);
                uint64_t maxT = (uint64_t)pipe.maxTotalThreadsPerThreadgroup;
                if (tpw < 1 || tph < 1 || tpd < 1 || tpw > maxT || tph > maxT || tpd > maxT
                    || (uint64_t)tph > maxT / (uint64_t)tpw
                    || (uint64_t)tpd > maxT / ((uint64_t)tpw * (uint64_t)tph)) {
                    failure = [NSString stringWithFormat:@"threadgroup %ux%ux%u > %llu", tpw, tph, tpd, maxT];
                    break;
                }
                if (tgw > 0 && tgh > 0 && tgd > 0) {
                    [compute dispatchThreadgroups:MTLSizeMake(tgw, tgh, tgd)
                            threadsPerThreadgroup:MTLSizeMake(tpw, tph, tpd)];
                }
                dispatches++;
                break;
            }

            case MTLV_OP_BARRIER:
                if (compute) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers];
                break;

            case MTLV_OP_ENC_BLIT:
                endEncoders();
                blit = [cb blitCommandEncoder];
                break;

            case MTLV_OP_BLIT_COPY: {
                if (body < 32) { failure = @"short op 25"; break; }
                if (!blit) { failure = @"no blit encoder"; break; }
                uint32_t      src = load_u32(b), dst = load_u32(b + 4);
                uint64_t      so = load_u64(b + 8), dO = load_u64(b + 16), sz = load_u64(b + 24);
                id<MTLBuffer> rs = (__bridge id<MTLBuffer>)c->blob(c->blobUser, src);
                id<MTLBuffer> rd = (__bridge id<MTLBuffer>)c->blob(c->blobUser, dst);
                if (!rs || !rd) {
                    failure = [NSString stringWithFormat:@"blit copy: resource %u or %u is not this context's", src, dst];
                    break;
                }
                if (!fits(so, sz, (uint64_t)rs.length) || !fits(dO, sz, (uint64_t)rd.length)) {
                    failure = @"blit copy out of range";
                    break;
                }
                if (sz > 0) {
                    [blit copyFromBuffer:rs sourceOffset:(NSUInteger)so
                                toBuffer:rd destinationOffset:(NSUInteger)dO
                                    size:(NSUInteger)sz];
                }
                break;
            }

            case MTLV_OP_BLIT_FILL: {
                if (body < 24) { failure = @"short op 26"; break; }
                if (!blit) { failure = @"no blit encoder"; break; }
                uint32_t      res = load_u32(b);
                uint8_t       val = (uint8_t)load_u32(b + 4);
                uint64_t      fo = load_u64(b + 8), fl = load_u64(b + 16);
                id<MTLBuffer> rr = (__bridge id<MTLBuffer>)c->blob(c->blobUser, res);
                if (!rr) {
                    failure = [NSString stringWithFormat:@"blit fill: resource %u is not this context's", res];
                    break;
                }
                if (!fits(fo, fl, (uint64_t)rr.length)) {
                    failure = @"fill out of range";
                    break;
                }
                if (fl > 0) {
                    [blit fillBuffer:rr range:NSMakeRange((NSUInteger)fo, (NSUInteger)fl) value:val];
                }
                break;
            }

            case MTLV_OP_ENC_END:
                endEncoders();
                break;

            case MTLV_OP_EVENT_SIGNAL:
            case MTLV_OP_EVENT_WAIT: {
                if (body < 16) { failure = [NSString stringWithFormat:@"short op %u", op]; break; }
                uint32_t           evID = load_u32(b);
                uint64_t           val = load_u64(b + 8);
                id<MTLSharedEvent> ev = c->events[@(evID)];
                if (!ev) { failure = [NSString stringWithFormat:@"no event %u", evID]; break; }
                endEncoders();
                if (op == MTLV_OP_EVENT_SIGNAL) {
                    [cb encodeSignalEvent:ev value:val];
                } else {
                    [cb encodeWaitForEvent:ev value:val];
                    [waited addObject:ev];
                }
                break;
            }

            default:
                failure = [NSString stringWithFormat:@"unknown op %u", op];
                break;
            }
            off += recLen;
        }
        endEncoders();

        if (failure) {
            done(user, seq, slot, -1, failure.UTF8String, dispatches);
            return;
        }

        c->inFlight++;
        uint64_t sub = ++c->submissions;
        if (waited.count > 0) c->waits[@(sub)] = waited;
        uint32_t cbSeq = seq, cbSlot = slot, cbDispatches = dispatches;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            @autoreleasepool {
                NSError*  e = completed.error;
                NSString* errStr = e ? e.localizedDescription : nil;
                dispatch_async(c->queue, ^{
                    @autoreleasepool {
                        c->inFlight--;
                        [c->waits removeObjectForKey:@(sub)];
                        done(user, cbSeq, cbSlot, errStr ? -1 : 0, errStr ? errStr.UTF8String : NULL, cbDispatches);
                    }
                });
            }
        }];
        [cb commit];
    }
}
