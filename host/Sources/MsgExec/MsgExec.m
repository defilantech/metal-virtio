// Objective-C message executor for the metal-cpp guest path. Each guest message names a receiver
// handle (or a class), a selector and its arguments; the receiver's own method signature lays them
// out. Built without ARC: the handle table owns exactly one reference to every object in it.
//
// The guest is untrusted. A message runs only if its (class or protocol, selector) pair is on the
// allowlist generated from metal-cpp (mtlcpp_allowlist.inc, which leaves out anything that reaches
// host files, processes or Mach ports), and every argument must match the method's real type:
// plain values only where the method takes numbers or structs of numbers, bytes only for const
// pointers with a known length, objects only where it takes an object (never a block).
//
// Speed: names arrive once per context as ids (mtlcpp_wire.h), and each (class, selector) pair is
// resolved once per context: the allowlist verdict, the method signature, the argument types and a
// prepared libffi call (NSInvocation for the few signatures libffi is not given here). Handles
// live in a C hash table. The context runs on one serial queue.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <ffi/ffi.h>
#include <dlfcn.h>
#include <os/lock.h>

#include "MsgExec.h"
#include "../../../poc/mtlcpp/runtime/mtlcpp_wire.h"
#include "mtlcpp_allowlist.inc"

#if __has_feature(objc_arc)
#error "MsgExec.m manages references by hand; build it with -fno-objc-arc"
#endif

enum { kMaxArgs = 32, kMaxValue = 64 /* bytes of a by-value argument on the libffi path */ };

enum { FN_NONE, FN_CREATE_DEVICE, FN_COPY_DEVICES, FN_BLOB_BUFFER, FN_DROP, FN_CONSTANT, FN_BUF_WRITE, FN_BUF_READ };

enum {
    ALLOC_NONE = 0,
    ALLOC_ARG0_LEN,    // newBufferWithLength:options:, placementSparse, newAccelerationStructureWithSize:
    ALLOC_ARG1_LEN,    // newBufferWithBytes:length:options:
    ALLOC_HEAP_DESC,   // newHeapWithDescriptor:
    ALLOC_TEX_DESC,    // newTextureWithDescriptor:
    ALLOC_ACCEL_DESC,  // newAccelerationStructureWithDescriptor:
    ALLOC_TENSOR_DESC, // newTensorWithDescriptor:error:, newTensorWithDescriptor:attachments:error:
};

// Direct objc_msgSend dispatch for the hottest Metal signatures, bypassing libffi after all
// allowlist, argument-type, object-class, and index-range checks have passed.
enum {
    FAST_NONE = 0,
    FAST_V_0,      // void (id, SEL)
    FAST_O_0,      // id   (id, SEL)
    FAST_V_O,      // void (id, SEL, id)
    FAST_V_Q,      // void (id, SEL, uint64_t)
    FAST_V_OQ,     // void (id, SEL, id, uint64_t)
    FAST_V_QQ,     // void (id, SEL, uint64_t, uint64_t)
    FAST_V_OQQ,    // void (id, SEL, id, uint64_t, uint64_t)
    FAST_V_PQQ,    // void (id, SEL, const void*, uint64_t, uint64_t)
    FAST_V_SIZE2,  // void (id, SEL, MTLSize, MTLSize)
    FAST_V_OQOQQ,  // void (id, SEL, id, uint64_t, id, uint64_t, uint64_t)
};

typedef struct MXMethod MXMethod;

typedef struct {
    NSString* name;        // retained; nil while undefined
    SEL       sel;         // only for selector names on the allowlist
    Class     cls;         // only for classes metal-cpp names
    int       fn;          // runtime operation, for MTLCPP_MSG_FUNCTION
    Class     lastCls;     // MRU target class for this selector
    MXMethod* lastMethod;  // cached method for lastCls
} MXName;

// One selector on one class, resolved once.
struct MXMethod {
    Class              key_cls;  // object_getClass(target): the metaclass for class messages
    SEL                key_sel;
    BOOL               allowed;
    NSMethodSignature* ms;   // retained; nil if the receiver does not respond
    NSInvocation*      inv;  // retained, reused
    uint32_t           nargs;
    char               ret;  // first character of the bare return type
    NSUInteger         retLen;
    BOOL               owned, isInit, isAlloc;
    BOOL               isEndEncoding;
    BOOL               isRecommendedWorkingSet;
    BOOL               isNewArgTable;
    BOOL               isLibraryCompile;
    uint8_t            allocKind;
    int                blocking;  // 1: waitUntilCompleted/Scheduled, 2: waitUntilSignaledValue:timeoutMS:
    int8_t             returnsEncoder;  // -1 unknown, 0 no, 1 yes (seen once a result comes back)
    BOOL               constant;        // a getter fixed for the object's lifetime (constant_getter)
    const char*        raw[kMaxArgs];   // argument types as declared (with qualifiers)
    const char*        type[kMaxArgs];  // without qualifiers
    NSUInteger         size[kMaxArgs];
    BOOL               valueOK[kMaxArgs];   // numbers or a struct of numbers
    const mtlcpp_mem_rule* mem[kMaxArgs];   // how big this pointer argument is (mtlcpp_wire.h), or NULL
    BOOL               outParam[kMaxArgs];  // the method writes one object back through it (kOutParams)
    BOOL               blobData[kMaxArgs];  // newLibraryWithData:'s data: the guest sends a blob
    const char*        blockKinds[kMaxArgs];  // a block's parameter kinds (kBlocks), or NULL
    BOOL               blockOnce[kMaxArgs];
    // What an object argument (or each element of an object array) must be: a protocol, else a class;
    // neither for a non-object argument or one metal-cpp types as NS::Object. expectBad: the allowlist
    // names a type this Mac doesn't have, so the argument is refused (fail closed).
    Protocol*          expectProto[kMaxArgs];
    Class              expectClass[kMaxArgs];
    Class              lastOkCls[kMaxArgs];  // fast-path cache for verified protocol-conforming Class
    BOOL               expectBad[kMaxArgs];
    // For an NSArray<P> argument (objargs): what every element must conform to.
    Protocol*          elemProto[kMaxArgs];
    // Argument-table indexes and ranges (index_rules): release Metal writes at an index-scaled offset
    // without checking it, so a value argument with a rule must fall below argLimit.
    uint8_t            argRule[kMaxArgs];
    uint8_t            argSlotKind[kMaxArgs];  // 1=buffer, 2=texture, 3=sampler on MTL4ArgumentTable
    uint32_t           argLimit[kMaxArgs];
    uint8_t            fastKind;
    BOOL               useFFI;
    ffi_cif            cif;
    ffi_type*          atypes[kMaxArgs + 2];
    void*              arena;  // ffi_type structs built for this method (a linked list)
};

static void index_rules(MXMethod* m, id target, NSString* selName);

// Getters whose answer is fixed for an object's lifetime, so the guest may keep it
// (MTLCPP_RET_CONSTANT): MLX asks the device's maxBufferLength on every allocation and a
// pipeline's maxTotalThreadsPerThreadgroup on every dispatch, a round trip each. By protocol: a
// guest can hold an object without knowing its class (an element of MTLCopyAllDevices()).
static BOOL constant_getter(id target, BOOL isClassMsg, NSString* sel) {
    static NSDictionary<NSString*, NSSet<NSString*>*>* table;
    static dispatch_once_t                              once;
    dispatch_once(&once, ^{
        table = [@{
            @"MTLDevice" : [NSSet setWithArray:@[ @"maxBufferLength", @"maxThreadgroupMemoryLength", @"maxThreadsPerThreadgroup",
                                                  @"hasUnifiedMemory", @"registryID" ]],
            @"MTLComputePipelineState" :
                [NSSet setWithArray:@[ @"maxTotalThreadsPerThreadgroup", @"threadExecutionWidth", @"staticThreadgroupMemoryLength" ]],
            @"MTLRenderPipelineState" : [NSSet setWithArray:@[ @"maxTotalThreadsPerThreadgroup" ]],
            @"MTLResource" : [NSSet setWithArray:@[ @"heap", @"heapOffset", @"storageMode", @"cpuCacheMode", @"hazardTrackingMode",
                                                    @"resourceOptions", @"allocatedSize" ]],
            @"MTLBuffer" : [NSSet setWithArray:@[ @"length", @"gpuAddress" ]],
            @"MTLTexture" : [NSSet setWithArray:@[ @"width", @"height", @"depth", @"pixelFormat", @"textureType",
                                                   @"mipmapLevelCount", @"arrayLength", @"sampleCount", @"usage" ]],
        } retain];
    });
    if (isClassMsg) return NO;
    for (NSString* proto in table) {
        if (![table[proto] containsObject:sel]) continue;
        Protocol* p = NSProtocolFromString(proto);
        if (p && [target conformsToProtocol:p]) return YES;
    }
    return NO;
}

// Handle table: open addressing with linear probing, keyed by the guest's handle (never 0).
typedef struct {
    uint64_t key;
    id       obj;    // retained by the table
    BOOL     isNil;   // the call that produced this handle returned nil
    BOOL     uninit;  // made by +alloc and not yet initialized: only an init* message may reach it
} HSlot;

// One call of a host block, waiting for the guest. Object arguments are retained until bound.
@interface MXEvent : NSObject {
@public
    uint64_t cb;
    uint32_t flags;
    uint32_t n;
    char     kinds[4];
    uint64_t words[4];
    id       objs[4];
    uint64_t guestHandle;  // the receiver's handle: reused if the argument is still that object
}
@end

@implementation MXEvent
- (void)dealloc {
    for (int i = 0; i < 4; i++) [objs[i] release];
    [super dealloc];
}
@end

@interface MXContext : NSObject {
@public
    HSlot*                 slots;
    size_t                 slotCap, slotCount;
    msgexec_blob_fn        blob;
    void*                  blobUser;
    uint64_t               maxGpuBytes;
    msgexec_mem_reserve_fn memReserve;
    msgexec_mem_release_fn memRelease;
    void*                  memUser;
    MXName*                names;
    uint32_t             nameCap;
    MXMethod**           methods;  // open addressing on (class, selector)
    size_t               methodCap, methodCount;
    NSString*            stickyError;  // from a batch the guest did not wait for
    NSHashTable*         openEncoders;  // encoders not yet ended: Metal aborts if one is freed open
    dispatch_queue_t     queue;         // the context's serial queue (retained)
    int                  waitsInFlight; // blocking waits running off the queue (on it only)
    os_unfair_lock       evLock;       // guards the four fields below (blocks post from Metal's threads)
    NSMutableArray*      events;       // MXEvent
    uint64_t             eventsPosted;
    msgexec_ready_fn     ready;
    void*                readyUser;
    uint64_t             nextHostHandle;
}
@end

static void arena_free(void* a) {
    while (a) {
        void* next = *(void**)a;
        free(a);
        a = next;
    }
}

@implementation MXContext
- (void)dealloc {
    // A guest that exits (or is killed) mid-encode leaves encoders open; end them before release.
    for (id<MTLCommandEncoder> e in openEncoders.allObjects) [e endEncoding];
    [openEncoders release];
    [queue release];
    for (size_t i = 0; i < slotCap; i++)
        if (slots[i].key) [slots[i].obj release];
    free(slots);
    for (uint32_t i = 0; i < nameCap; i++) [names[i].name release];
    free(names);
    for (size_t i = 0; i < methodCap; i++) {
        if (!methods[i]) continue;
        [methods[i]->ms release];
        [methods[i]->inv release];
        arena_free(methods[i]->arena);
        free(methods[i]);
    }
    free(methods);
    [stickyError release];
    [events release];
    [super dealloc];
}
@end

typedef struct {
    const uint8_t* p;
    const uint8_t* end;
    int            bad;
} Rd;

static uint32_t rd_u32(Rd* r) {
    if (r->bad || r->end - r->p < 4) { r->bad = 1; return 0; }
    uint32_t v;
    memcpy(&v, r->p, 4);
    r->p += 4;
    return v;
}

static uint64_t rd_u64(Rd* r) {
    if (r->bad || r->end - r->p < 8) { r->bad = 1; return 0; }
    uint64_t v;
    memcpy(&v, r->p, 8);
    r->p += 8;
    return v;
}

static const uint8_t* rd_bytes(Rd* r, uint32_t n) {
    uint64_t padded = ((uint64_t)n + 3) & ~3ull;
    if (r->bad || (uint64_t)(r->end - r->p) < padded) { r->bad = 1; return NULL; }
    const uint8_t* b = r->p;
    r->p += padded;
    return b;
}

static void put_u32(NSMutableData* d, uint32_t v) { [d appendBytes:&v length:4]; }

static void put_bytes(NSMutableData* d, const void* b, uint32_t n) {
    put_u32(d, n);
    [d appendBytes:b length:n];
    static const uint8_t zero[4] = {0};
    if (n & 3) [d appendBytes:zero length:4 - (n & 3)];
}

// Skip Objective-C type qualifiers (const, in, out, ...) to the type itself.
static const char* bare_type(const char* t) {
    while (*t && strchr("rnNoORV", *t)) t++;
    return t;
}

// The receiver hands back a reference the caller owns (+1).
static BOOL returns_owned(NSString* sel) {
    for (NSString* family in @[ @"alloc", @"new", @"copy", @"mutableCopy", @"init" ]) {
        if ([sel hasPrefix:family]) {
            if (sel.length == family.length) return YES;
            unichar c = [sel characterAtIndex:family.length];
            if (!(c >= 'a' && c <= 'z')) return YES;  // newBuffer..., initWith..., copy:
        }
    }
    return NO;
}

// ---- allowlist ------------------------------------------------------------------------------------

static NSDictionary* gInstanceOwners;  // selector -> owners (protocol or class names)
static NSDictionary* gClassOwners;     // selector -> classes, for class methods
static NSSet*        gClasses;         // classes a guest may name
static NSSet*        gSelectors;       // every selector a guest may send

static void load_allowlist(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary* inst = [[NSMutableDictionary alloc] init];
        NSMutableDictionary* cls = [[NSMutableDictionary alloc] init];
        for (size_t i = 0; i < sizeof kAllow / sizeof kAllow[0]; i++) {
            NSMutableDictionary* d = kAllow[i].is_class ? cls : inst;
            NSString*            sel = @(kAllow[i].selector);
            NSMutableArray*      owners = d[sel];
            if (!owners) {
                owners = [NSMutableArray array];
                d[sel] = owners;
            }
            [owners addObject:@[@(kAllow[i].owner), @(kAllow[i].objargs)]];
        }
        NSMutableSet* classes = [[NSMutableSet alloc] init];
        for (size_t i = 0; i < sizeof kAllowClasses / sizeof kAllowClasses[0]; i++) [classes addObject:@(kAllowClasses[i])];
        NSMutableSet* sels = [[NSMutableSet alloc] initWithArray:inst.allKeys];
        [sels addObjectsFromArray:cls.allKeys];
        [sels addObject:@"alloc"];
        gInstanceOwners = inst;
        gClassOwners = cls;
        gClasses = classes;
        gSelectors = sels;
    });
}

// Never run for a guest, whatever the generated table says (gen.py leaves them off it too): lifetime
// belongs to the handle table, and these leak host addresses or reach host files and Mach ports.
static BOOL denied_selector(NSString* selName) {
    static NSSet*         deny;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        deny = [[NSSet alloc] initWithArray:@[@"retain", @"release", @"autorelease", @"retainCount", @"dealloc", @"hash",
                                                @"description", @"debugDescription", @"newDefaultLibrary",
                                                @"newSharedTextureHandle"]];
    });
    return [deny containsObject:selName];
}

// The allowlist row that lets the guest send selName to target, as its expected object-argument types
// (kAllow's objargs), or nil if no row does.
static NSString* allowed_args(id target, BOOL isClassMsg, NSString* clsName, NSString* selName) {
    if (denied_selector(selName)) return nil;
    if (isClassMsg && [clsName isEqualToString:@"NSAutoreleasePool"]) return nil;
    if (isClassMsg) {
        if (![gClasses containsObject:clsName]) return nil;
        if ([selName isEqualToString:@"alloc"]) return @"";
        for (NSArray* row in gClassOwners[selName]) {
            NSString* o = row[0];
            Class     c = NSClassFromString(o);
            if ([o isEqualToString:clsName] || (c && [(Class)target isSubclassOfClass:c])) return row[1];
        }
        return nil;
    }
    for (NSArray* row in gInstanceOwners[selName]) {
        NSString* o = row[0];
        Protocol* p = NSProtocolFromString(o);
        if (p && [target conformsToProtocol:p]) return row[1];
        Class c = NSClassFromString(o);
        if (c && [target isKindOfClass:c]) return row[1];
    }
    return nil;
}

// ---- argument types ---------------------------------------------------------------------------------

static const char* kNumeric = "cCsSiIlLqQfdB";

// A struct whose members are all numbers (MTLSize, NSRange, MTLClearColor...); advances *pt past it.
static BOOL numeric_struct(const char** pt) {
    const char* t = *pt;
    if (*t != '{') return NO;
    for (t++; *t && *t != '=' && *t != '}'; t++) {}
    if (*t != '=') return NO;
    t++;
    while (*t && *t != '}') {
        if (*t == '"') {  // member name
            for (t++; *t && *t != '"'; t++) {}
            if (!*t) return NO;
            t++;
            continue;
        }
        if (*t == '{') {
            if (!numeric_struct(&t)) return NO;
            continue;
        }
        if (!strchr(kNumeric, *t)) return NO;
        t++;
    }
    if (*t != '}') return NO;
    *pt = t + 1;
    return YES;
}

static BOOL value_type_ok(const char* t) {
    if (t[0] && strchr(kNumeric, t[0]) && !t[1]) return YES;
    return t[0] == '{' && numeric_struct(&t) && !*t;
}


// ---- handle table ----------------------------------------------------------------------------------

static size_t h_slot(uint64_t k, size_t cap) {
    k ^= k >> 30;
    k *= 0xBF58476D1CE4E5B9ull;
    k ^= k >> 27;
    k *= 0x94D049BB133111EBull;
    k ^= k >> 31;
    return (size_t)k & (cap - 1);
}

static HSlot* h_find(MXContext* ctx, uint64_t k) {
    if (!k || !ctx->slotCap) return NULL;
    for (size_t j = h_slot(k, ctx->slotCap); ctx->slots[j].key; j = (j + 1) & (ctx->slotCap - 1))
        if (ctx->slots[j].key == k) return &ctx->slots[j];
    return NULL;
}

static void h_grow(MXContext* ctx) {
    size_t cap = ctx->slotCap ? ctx->slotCap * 2 : 1024;
    HSlot* t = calloc(cap, sizeof(HSlot));
    for (size_t i = 0; i < ctx->slotCap; i++) {
        if (!ctx->slots[i].key) continue;
        size_t j = h_slot(ctx->slots[i].key, cap);
        while (t[j].key) j = (j + 1) & (cap - 1);
        t[j] = ctx->slots[i];
    }
    free(ctx->slots);
    ctx->slots = t;
    ctx->slotCap = cap;
}

// Stores obj (the table takes its own reference) or a nil marker under handle k.
static void h_put(MXContext* ctx, uint64_t k, id obj, BOOL isNil) {
    HSlot* e = h_find(ctx, k);
    if (e) {
        [obj retain];
        [e->obj release];
        e->obj = obj;
        e->isNil = isNil;
        e->uninit = NO;
        return;
    }
    if ((ctx->slotCount + 1) * 10 > ctx->slotCap * 7) h_grow(ctx);
    size_t j = h_slot(k, ctx->slotCap);
    while (ctx->slots[j].key) j = (j + 1) & (ctx->slotCap - 1);
    ctx->slots[j] = (HSlot){k, [obj retain], isNil, NO};
    ctx->slotCount++;
}

static void h_remove(MXContext* ctx, uint64_t k) {
    HSlot* e = h_find(ctx, k);
    if (!e) return;
    if (e->obj && [ctx->openEncoders containsObject:e->obj]) {
        [(id<MTLCommandEncoder>)e->obj endEncoding];  // the guest dropped it open; Metal would abort
        [ctx->openEncoders removeObject:e->obj];
    }
    [e->obj release];
    size_t cap = ctx->slotCap, i = (size_t)(e - ctx->slots), j = i;
    ctx->slots[i].key = 0;
    ctx->slotCount--;
    for (;;) {  // backward-shift deletion keeps every probe chain unbroken
        j = (j + 1) & (cap - 1);
        if (!ctx->slots[j].key) break;
        size_t home = h_slot(ctx->slots[j].key, cap);
        if (((j - home) & (cap - 1)) >= ((j - i) & (cap - 1))) {
            ctx->slots[i] = ctx->slots[j];
            ctx->slots[j].key = 0;
            i = j;
        }
    }
}

// ---- libffi types from Objective-C type encodings -------------------------------------------------

static void* arena_alloc(void** arena, size_t n) {
    void** p = calloc(1, sizeof(void*) + n);
    *p = *arena;
    *arena = p;
    return p + 1;
}

// The ffi_type for the encoding at *pt, advancing past it; NULL for anything not handled here
// (unions, bitfields, arrays by value), which then goes through NSInvocation.
static ffi_type* ffi_for(const char** pt, void** arena) {
    const char* t = bare_type(*pt);
    ffi_type*   r = NULL;
    switch (*t) {
    case 'c': r = &ffi_type_sint8; t++; break;
    case 'C': case 'B': r = &ffi_type_uint8; t++; break;
    case 's': r = &ffi_type_sint16; t++; break;
    case 'S': r = &ffi_type_uint16; t++; break;
    case 'i': case 'l': r = &ffi_type_sint32; t++; break;
    case 'I': case 'L': r = &ffi_type_uint32; t++; break;
    case 'q': r = &ffi_type_sint64; t++; break;
    case 'Q': r = &ffi_type_uint64; t++; break;
    case 'f': r = &ffi_type_float; t++; break;
    case 'd': r = &ffi_type_double; t++; break;
    case 'v': r = &ffi_type_void; t++; break;
    case '@': case '#': case ':': case '*': case '^': {
        NSUInteger size = 0, align = 0;
        t = NSGetSizeAndAlignment(t, &size, &align);  // skips pointees, block markers, class names
        r = &ffi_type_pointer;
        break;
    }
    case '{': {
        const char* q = t + 1;
        while (*q && *q != '=' && *q != '}') q++;
        if (*q != '=') return NULL;  // opaque struct
        q++;
        ffi_type* members[32];
        int       n = 0;
        while (*q && *q != '}') {
            if (*q == '"') {  // member name
                for (q++; *q && *q != '"'; q++) {}
                if (!*q) return NULL;
                q++;
                continue;
            }
            if (n == 31) return NULL;
            ffi_type* m = ffi_for(&q, arena);
            if (!m || m == &ffi_type_void) return NULL;
            members[n++] = m;
        }
        if (*q != '}' || n == 0) return NULL;
        ffi_type*  st = arena_alloc(arena, sizeof(ffi_type));
        ffi_type** el = arena_alloc(arena, sizeof(ffi_type*) * (n + 1));
        memcpy(el, members, sizeof(ffi_type*) * n);
        st->type = FFI_TYPE_STRUCT;
        st->elements = el;
        r = st;
        t = q + 1;
        break;
    }
    default:
        return NULL;
    }
    while (*t >= '0' && *t <= '9') t++;  // stack offsets in method type strings
    *pt = t;
    return r;
}

// ---- names and methods ---------------------------------------------------------------------------

static void define_name(MXContext* ctx, uint32_t id, const uint8_t* b, uint32_t n) {
    if (id == 0 || id >= MTLCPP_MAX_NAMES || n > MTLCPP_MAX_NAME) return;  // stays undefined
    if (id >= ctx->nameCap) {
        uint32_t cap = ctx->nameCap ? ctx->nameCap : 256;
        while (cap <= id) cap *= 2;
        if (cap > MTLCPP_MAX_NAMES) cap = MTLCPP_MAX_NAMES;
        ctx->names = realloc(ctx->names, cap * sizeof(MXName));
        memset(ctx->names + ctx->nameCap, 0, (cap - ctx->nameCap) * sizeof(MXName));
        ctx->nameCap = cap;
    }
    MXName* e = &ctx->names[id];
    [e->name release];
    memset(e, 0, sizeof *e);
    NSString* s = [[NSString alloc] initWithBytes:b length:n encoding:NSUTF8StringEncoding];
    if (!s) return;
    e->name = s;
    if ([gSelectors containsObject:s]) e->sel = NSSelectorFromString(s);
    if ([gClasses containsObject:s]) e->cls = NSClassFromString(s);
    if ([s isEqualToString:@MTLCPP_FN_CREATE_DEVICE]) e->fn = FN_CREATE_DEVICE;
    else if ([s isEqualToString:@MTLCPP_FN_COPY_DEVICES]) e->fn = FN_COPY_DEVICES;
    else if ([s isEqualToString:@MTLCPP_FN_BLOB_BUFFER]) e->fn = FN_BLOB_BUFFER;
    else if ([s isEqualToString:@MTLCPP_FN_DROP]) e->fn = FN_DROP;
    else if ([s isEqualToString:@MTLCPP_FN_CONSTANT]) e->fn = FN_CONSTANT;
    else if ([s isEqualToString:@MTLCPP_FN_BUF_WRITE]) e->fn = FN_BUF_WRITE;
    else if ([s isEqualToString:@MTLCPP_FN_BUF_READ]) e->fn = FN_BUF_READ;
}

static MXName* name_at(MXContext* ctx, uint32_t id) {
    return id && id < ctx->nameCap && ctx->names[id].name ? &ctx->names[id] : NULL;
}

static size_t method_slot(Class c, SEL s, size_t cap) {
    uintptr_t h = ((uintptr_t)c >> 3) * 0x9E3779B97F4A7C15ull ^ ((uintptr_t)sel_getName(s) >> 3) * 0xC2B2AE3D27D4EB4Full;
    return (size_t)(h ^ (h >> 29)) & (cap - 1);
}

static void method_insert(MXContext* ctx, MXMethod* m) {
    if ((ctx->methodCount + 1) * 2 > ctx->methodCap) {
        size_t     cap = ctx->methodCap ? ctx->methodCap * 2 : 256;
        MXMethod** t = calloc(cap, sizeof(MXMethod*));
        for (size_t i = 0; i < ctx->methodCap; i++) {
            MXMethod* e = ctx->methods[i];
            if (!e) continue;
            size_t j = method_slot(e->key_cls, e->key_sel, cap);
            while (t[j]) j = (j + 1) & (cap - 1);
            t[j] = e;
        }
        free(ctx->methods);
        ctx->methods = t;
        ctx->methodCap = cap;
    }
    size_t j = method_slot(m->key_cls, m->key_sel, ctx->methodCap);
    while (ctx->methods[j]) j = (j + 1) & (ctx->methodCap - 1);
    ctx->methods[j] = m;
    ctx->methodCount++;
}

static MXMethod* method_for(MXContext* ctx, id target, BOOL isClassMsg, MXName* cn, MXName* sn) {
    Class k = object_getClass(target);
    if (ctx->methodCap) {
        for (size_t j = method_slot(k, sn->sel, ctx->methodCap); ctx->methods[j]; j = (j + 1) & (ctx->methodCap - 1))
            if (ctx->methods[j]->key_cls == k && ctx->methods[j]->key_sel == sn->sel) {
                sn->lastCls = k;
                sn->lastMethod = ctx->methods[j];
                return ctx->methods[j];
            }
    }
    MXMethod* m = calloc(1, sizeof *m);
    m->key_cls = k;
    m->key_sel = sn->sel;
    NSString* expect = allowed_args(target, isClassMsg, cn ? cn->name : nil, sn->name);
    m->allowed = expect != nil;
    if (expect.length) {
        NSArray<NSString*>* names = [expect componentsSeparatedByString:@","];
        for (NSUInteger i = 0; i < names.count && i < kMaxArgs; i++) {
            NSString* n = names[i];
            if (!n.length || [n isEqualToString:@"*"]) continue;
            if ([n hasPrefix:@"NSArray<"] && [n hasSuffix:@">"]) {
                m->expectClass[i] = [NSArray class];
                m->elemProto[i] = NSProtocolFromString([n substringWithRange:NSMakeRange(8, n.length - 9)]);
                if (!m->elemProto[i]) m->expectBad[i] = YES;
                continue;
            }
            if ((m->expectProto[i] = NSProtocolFromString(n))) continue;
            if ((m->expectClass[i] = NSClassFromString(n))) continue;
            m->expectBad[i] = YES;
        }
    }
    m->owned = returns_owned(sn->name);
    m->isInit = !isClassMsg && [sn->name hasPrefix:@"init"];
    m->isAlloc = isClassMsg && [sn->name isEqualToString:@"alloc"];
    m->isEndEncoding = !isClassMsg && [sn->name isEqualToString:@"endEncoding"];
    if (!isClassMsg && [target conformsToProtocol:@protocol(MTLDevice)]) {
        NSString* s = sn->name;
        if ([s isEqualToString:@"recommendedMaxWorkingSetSize"]) {
            m->isRecommendedWorkingSet = YES;
        } else if ([s isEqualToString:@"newArgumentTableWithDescriptor:error:"]) {
            m->isNewArgTable = YES;
        } else if ([s hasPrefix:@"newLibraryWithSource:"]) {
            m->isLibraryCompile = YES;
        } else if ([s isEqualToString:@"newBufferWithLength:options:"] ||
                   [s isEqualToString:@"newBufferWithLength:options:placementSparsePageSize:"] ||
                   [s isEqualToString:@"newAccelerationStructureWithSize:"]) {
            m->allocKind = ALLOC_ARG0_LEN;
        } else if ([s isEqualToString:@"newBufferWithBytes:length:options:"]) {
            m->allocKind = ALLOC_ARG1_LEN;
        } else if ([s isEqualToString:@"newHeapWithDescriptor:"]) {
            m->allocKind = ALLOC_HEAP_DESC;
        } else if ([s isEqualToString:@"newTextureWithDescriptor:"]) {
            m->allocKind = ALLOC_TEX_DESC;
        } else if ([s isEqualToString:@"newAccelerationStructureWithDescriptor:"]) {
            m->allocKind = ALLOC_ACCEL_DESC;
        } else if ([s isEqualToString:@"newTensorWithDescriptor:error:"] ||
                   [s isEqualToString:@"newTensorWithDescriptor:attachments:error:"]) {
            m->allocKind = ALLOC_TENSOR_DESC;
        }
    }
    m->returnsEncoder = -1;
    m->constant = m->allowed && constant_getter(target, isClassMsg, sn->name);
    if (m->allowed) {
        NSMethodSignature* ms = [target methodSignatureForSelector:sn->sel];
        if (ms && ms.numberOfArguments - 2 <= kMaxArgs) {
            m->ms = [ms retain];
            m->inv = [[NSInvocation invocationWithMethodSignature:ms] retain];
            m->inv.selector = sn->sel;
            m->nargs = (uint32_t)ms.numberOfArguments - 2;
            m->ret = bare_type(ms.methodReturnType)[0];
            m->retLen = ms.methodReturnLength;
            const char* selC = sn->name.UTF8String;
            m->useFFI = m->retLen <= 256;
            m->atypes[0] = &ffi_type_pointer;
            m->atypes[1] = &ffi_type_pointer;
            for (uint32_t i = 0; i < m->nargs; i++) {
                m->raw[i] = [ms getArgumentTypeAtIndex:i + 2];
                m->type[i] = bare_type(m->raw[i]);
                NSUInteger align = 0;
                NSGetSizeAndAlignment(m->type[i], &m->size[i], &align);
                m->valueOK[i] = value_type_ok(m->type[i]);
                m->mem[i] = mtlcpp_mem_rule_for(selC, i);
                m->blobData[i] = i == 0 && !strcmp(selC, "newLibraryWithData:error:");
                for (size_t o = 0; o < sizeof kOutParams / sizeof kOutParams[0]; o++)
                    if (kOutParams[o].arg == i && !strcmp(kOutParams[o].selector, selC)) m->outParam[i] = YES;
                for (size_t b = 0; b < sizeof kBlocks / sizeof kBlocks[0]; b++) {
                    if (strcmp(kBlocks[b].selector, selC) || kBlocks[b].arg != i) continue;
                    m->blockKinds[i] = kBlocks[b].kinds;
                    m->blockOnce[i] = kBlocks[b].once;
                }
                const char* tp = m->type[i];
                m->atypes[i + 2] = ffi_for(&tp, &m->arena);
                if (!m->atypes[i + 2] || m->size[i] > kMaxValue) m->useFFI = NO;
            }
            index_rules(m, target, sn->name);
            const char* rp = ms.methodReturnType;
            ffi_type*   rt = ffi_for(&rp, &m->arena);
            if (!rt) m->useFFI = NO;
            if (m->useFFI && ffi_prep_cif(&m->cif, FFI_DEFAULT_ABI, m->nargs + 2, rt, m->atypes) != FFI_OK) m->useFFI = NO;
            // Classify hottest exact signatures for direct objc_msgSend dispatch (no libffi overhead).
            if (m->useFFI) {
                const char* t0 = m->nargs > 0 ? m->type[0] : "";
                const char* t1 = m->nargs > 1 ? m->type[1] : "";
                const char* t2 = m->nargs > 2 ? m->type[2] : "";
                const char* t3 = m->nargs > 3 ? m->type[3] : "";
                const char* t4 = m->nargs > 4 ? m->type[4] : "";
                BOOL        isQ0 = m->nargs > 0 && (t0[0] == 'Q' || t0[0] == 'q') && m->size[0] == 8;
                BOOL        isQ1 = m->nargs > 1 && (t1[0] == 'Q' || t1[0] == 'q') && m->size[1] == 8;
                BOOL        isQ2 = m->nargs > 2 && (t2[0] == 'Q' || t2[0] == 'q') && m->size[2] == 8;
                BOOL        isQ4 = m->nargs > 4 && (t4[0] == 'Q' || t4[0] == 'q') && m->size[4] == 8;
                BOOL        isO0 = m->nargs > 0 && t0[0] == '@' && t0[1] != '?';
                BOOL        isO2 = m->nargs > 2 && t2[0] == '@' && t2[1] != '?';
                BOOL        isP0 = m->nargs > 0 && t0[0] == '^' && m->size[0] == sizeof(void*);
                if (m->ret == 'v') {
                    if (m->nargs == 0) {
                        m->fastKind = FAST_V_0;
                    } else if (m->nargs == 1 && isO0) {
                        m->fastKind = FAST_V_O;
                    } else if (m->nargs == 1 && isQ0) {
                        m->fastKind = FAST_V_Q;
                    } else if (m->nargs == 2 && isO0 && isQ1) {
                        m->fastKind = FAST_V_OQ;
                    } else if (m->nargs == 2 && isQ0 && isQ1) {
                        m->fastKind = FAST_V_QQ;
                    } else if (m->nargs == 2 && m->size[0] == sizeof(MTLSize) && m->size[1] == sizeof(MTLSize) &&
                               t0[0] == '{' && t1[0] == '{' &&
                               ([sn->name isEqualToString:@"dispatchThreadgroups:threadsPerThreadgroup:"] ||
                                [sn->name isEqualToString:@"dispatchThreads:threadsPerThreadgroup:"])) {
                        m->fastKind = FAST_V_SIZE2;
                    } else if (m->nargs == 3 && isO0 && isQ1 && isQ2) {
                        m->fastKind = FAST_V_OQQ;
                    } else if (m->nargs == 3 && isP0 && isQ1 && isQ2) {
                        m->fastKind = FAST_V_PQQ;
                    } else if (m->nargs == 5 && isO0 && isQ1 && isO2 &&
                               (t3[0] == 'Q' || t3[0] == 'q') && m->size[3] == 8 && isQ4) {
                        m->fastKind = FAST_V_OQOQQ;
                    }
                } else if (m->ret == '@' && m->nargs == 0 && m->retLen == sizeof(id)) {
                    m->fastKind = FAST_O_0;
                }
            }
            // Calls that block until the GPU (or another thread) gets somewhere run off the queue.
            if (!isClassMsg && m->ret == 'v' && m->nargs == 0 && [target conformsToProtocol:@protocol(MTLCommandBuffer)] &&
                ([sn->name isEqualToString:@"waitUntilCompleted"] || [sn->name isEqualToString:@"waitUntilScheduled"]))
                m->blocking = 1;
            if (!isClassMsg && [sn->name isEqualToString:@"waitUntilSignaledValue:timeoutMS:"] && m->nargs == 2 &&
                m->size[0] == 8 && m->size[1] == 8 && m->retLen == 1 && [target conformsToProtocol:@protocol(MTLSharedEvent)])
                m->blocking = 2;
        }
    }
    method_insert(ctx, m);
    sn->lastCls = k;
    sn->lastMethod = m;
    return m;
}

// ---- host-to-guest callbacks ----------------------------------------------------------------------

static void post_event(MXContext* ctx, MXEvent* ev) {
    msgexec_ready_fn fn = NULL;
    void*            user = NULL;
    os_unfair_lock_lock(&ctx->evLock);
    [ctx->events addObject:ev];
    ctx->eventsPosted++;
    if (ctx->ready) {
        fn = ctx->ready;
        user = ctx->readyUser;
        ctx->ready = NULL;
    }
    os_unfair_lock_unlock(&ctx->evLock);
    if (fn) fn(user);
}

// Scrubs Metal shader compiler diagnostics to keep only `program_source:` blocks (matching
// MtlvExec's guest_safe_diagnostics) and drops any other NSError userInfo entries so host paths
// or internal SDK header locations never reach the guest.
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

static NSError* sanitize_compile_error(NSError* err) {
    if (!err || ![err isKindOfClass:[NSError class]]) return err;
    NSString* desc = err.localizedDescription ?: @"";
    NSString* scrubbed = guest_safe_diagnostics(desc);
    return [NSError errorWithDomain:err.domain
                               code:err.code
                           userInfo:@{NSLocalizedDescriptionKey : scrubbed ?: @""}];
}

// The block Metal gets in place of the guest's: up to four parameters, each an object or an
// integer word (kinds from kBlocks, so from metal-cpp's declarations). Calling it posts an event.
// Holding the context (the block retains it when copied) keeps the event queue alive.
static id make_block(MXContext* ctx, uint64_t cb, const char* kinds, BOOL once, uint64_t recvHandle,
                     BOOL sanitizeError) {
    const size_t n = strlen(kinds);
    void (^b)(void*, void*, void*, void*) = ^(void* a0, void* a1, void* a2, void* a3) {
        void*    a[4] = {a0, a1, a2, a3};
        MXEvent* ev = [[MXEvent alloc] init];
        ev->cb = cb;
        ev->flags = once ? MTLCPP_EVENT_FINAL : 0;
        ev->n = (uint32_t)n;
        ev->guestHandle = recvHandle;
        for (size_t i = 0; i < n; i++) {
            ev->kinds[i] = kinds[i];
            if (kinds[i] == '@') {
                id obj = (id)a[i];
                if (sanitizeError && obj && [obj isKindOfClass:[NSError class]]) {
                    obj = sanitize_compile_error((NSError*)obj);
                }
                ev->objs[i] = [obj retain];  // alive only for this call otherwise
            } else {
                ev->words[i] = (uint64_t)a[i];
            }
        }
        // A completed handler's command buffer: its status is final, so the guest need not ask
        // (MLX checks it in every handler, a round trip each).
        if (n >= 1 && kinds[0] == '@' && a[0] && [(id)a[0] conformsToProtocol:@protocol(MTLCommandBuffer)] &&
            [(id<MTLCommandBuffer>)a[0] status] == MTLCommandBufferStatusCompleted)
            ev->flags |= MTLCPP_EVENT_COMPLETED;
        post_event(ctx, ev);
        [ev release];
    };
    return [b copy];
}

int32_t msgexec_events_wait(void* c, msgexec_ready_fn ready, void* user) {
    MXContext* ctx = (MXContext*)c;
    BOOL       now = NO;
    os_unfair_lock_lock(&ctx->evLock);
    if (ctx->ready) {
        os_unfair_lock_unlock(&ctx->evLock);
        return -1;
    }
    if (ctx->events.count) now = YES;
    else {
        ctx->ready = ready;
        ctx->readyUser = user;
    }
    os_unfair_lock_unlock(&ctx->evLock);
    if (now) ready(user);
    return 0;
}

void* msgexec_events_cancel(void* c) {
    MXContext* ctx = (MXContext*)c;
    os_unfair_lock_lock(&ctx->evLock);
    void* user = ctx->ready ? ctx->readyUser : NULL;
    ctx->ready = NULL;
    ctx->readyUser = NULL;
    os_unfair_lock_unlock(&ctx->evLock);
    return user;
}

uint32_t msgexec_events_take(void* c, uint8_t* out, size_t cap, size_t* len) {
    MXContext* ctx = (MXContext*)c;
    NSArray*   taken = nil;
    size_t     used = 0;
    os_unfair_lock_lock(&ctx->evLock);
    NSUInteger k = 0;
    for (; k < ctx->events.count; k++) {
        MXEvent* ev = ctx->events[k];
        size_t   sz = 16 + 16 * (size_t)ev->n;
        if (used + sz > cap) break;
        used += sz;
    }
    taken = [[ctx->events subarrayWithRange:NSMakeRange(0, k)] retain];
    [ctx->events removeObjectsInRange:NSMakeRange(0, k)];
    os_unfair_lock_unlock(&ctx->evLock);

    uint8_t* p = out;
    for (MXEvent* ev in taken) {
        memcpy(p, &ev->cb, 8);
        memcpy(p + 8, &ev->flags, 4);
        memcpy(p + 12, &ev->n, 4);
        p += 16;
        for (uint32_t i = 0; i < ev->n; i++) {
            uint32_t kind = ev->kinds[i] == '@' ? MTLCPP_ARG_OBJECT : MTLCPP_ARG_VALUE, eight = 8;
            uint64_t v = ev->words[i];
            if (ev->kinds[i] == '@') {
                id     o = ev->objs[i];
                HSlot* e = h_find(ctx, ev->guestHandle);
                if (!o) v = 0;
                else if (e && e->obj == o) v = ev->guestHandle;  // the guest still holds this object
                else {
                    v = (1ull << 63) | ++ctx->nextHostHandle;
                    h_put(ctx, v, o, NO);
                }
            }
            memcpy(p, &kind, 4);
            memcpy(p + 4, &eight, 4);
            memcpy(p + 8, &v, 8);
            p += 16;
        }
    }
    *len = used;
    uint32_t count = (uint32_t)taken.count;
    [taken release];
    return count;
}

// ---- running messages -----------------------------------------------------------------------------

struct Arg {
    uint32_t       kind, len;
    const uint8_t* bytes;
};

static uint64_t mem_size(const mtlcpp_mem_rule* rule, id target, const struct Arg* args, uint32_t nargs) {
    const uint8_t* vals[kMaxArgs];
    uint32_t       lens[kMaxArgs];
    for (uint32_t i = 0; i < nargs; i++) {
        vals[i] = args[i].bytes;
        lens[i] = args[i].kind == MTLCPP_ARG_VALUE ? args[i].len : 0;
    }
    unsigned px = 0;
    if (rule->rule == MTLCPP_LEN_TEXTURE && [target conformsToProtocol:@protocol(MTLTexture)])
        px = mtlcpp_format_block([(id<MTLTexture>)target pixelFormat]);
    return mtlcpp_mem_bytes(rule, vals, lens, nargs, px);
}

static void bind(MXContext* ctx, uint64_t handle, id obj, BOOL owned) {
    if (handle) h_put(ctx, handle, obj, obj == nil);
    if (owned) [obj release];  // the table's reference replaces the caller's
}

enum { RULE_NONE, RULE_INDEX, RULE_RANGE, RULE_TG_LENGTH, RULE_ARGBUF_OFFSET, RULE_ARGBUF_ELEMENT };
enum { SLOT_NONE = 0, SLOT_BUFFER = 1, SLOT_TEXTURE = 2, SLOT_SAMPLER = 3 };

static const char kArgTableBoundsKey = 0;

// Per-table bind-count caps captured from MTL4ArgumentTableDescriptor at creation time so an
// MTL4ArgumentTable created with smaller counts than Metal's per-function maximums (31/128/16)
// rejects out-of-range slots before Metal sees them.
@interface MXArgTableBounds : NSObject {
@public
    uint32_t maxBuffers;
    uint32_t maxTextures;
    uint32_t maxSamplers;
}
@end

@implementation MXArgTableBounds
@end

// Which value arguments are argument-table slots, and their bounds: on Metal encoders, argument tables and
// indirect commands, an argument whose selector keyword ends in "Index" (atIndex:, atBufferIndex:) is a
// slot, and a withRange: NSRange covers slots. Metal's per-function limits: 31 buffers (and bytes,
// threadgroup memory, function tables, addresses), 128 textures, 16 samplers, 8 color attachments.
// Argument encoders name [[id(n)]] slots of an argument buffer, which can go higher (65,536 here).
// setThreadgroupMemoryLength's length must be a multiple of 16 within the device's maximum.
static void index_rules(MXMethod* m, id target, NSString* selName) {
    static NSArray<Protocol*>* tables;
    static Protocol*           argEncoder;
    static dispatch_once_t     once;
    dispatch_once(&once, ^{
        NSMutableArray* a = [NSMutableArray array];
        for (NSString* n in @[@"MTLCommandEncoder", @"MTL4CommandEncoder", @"MTL4ArgumentTable", @"MTLIndirectRenderCommand",
                              @"MTLIndirectComputeCommand"]) {
            Protocol* p = NSProtocolFromString(n);
            if (p) [a addObject:p];
        }
        tables = [a copy];
        argEncoder = NSProtocolFromString(@"MTLArgumentEncoder");
    });
    // Fixed-size descriptor arrays (kDescriptorArrays): Metal indexes them without checking.
    for (size_t d = 0; d < sizeof kDescriptorArrays / sizeof kDescriptorArrays[0]; d++) {
        Class c = NSClassFromString(@(kDescriptorArrays[d].cls));
        if (!c || ![target isKindOfClass:c]) continue;
        uint32_t at = [selName isEqualToString:@"objectAtIndexedSubscript:"] ? 0 : [selName isEqualToString:@"setObject:atIndexedSubscript:"] ? 1 : ~0u;
        if (at < m->nargs) {
            m->argRule[at] = RULE_INDEX;
            m->argLimit[at] = kDescriptorArrays[d].size;
        }
        return;
    }
    // Function constants: MTLFunctionConstantValues asserts (in release builds too) at index 65,536.
    Class constants = NSClassFromString(@"MTLFunctionConstantValues");
    if (constants && [target isKindOfClass:constants]) {
        if ([selName isEqualToString:@"setConstantValue:type:atIndex:"] && m->nargs == 3) m->argRule[2] = RULE_INDEX;
        if ([selName isEqualToString:@"setConstantValues:type:withRange:"] && m->nargs == 3) m->argRule[2] = RULE_RANGE;
        m->argLimit[2] = 65536;
        return;
    }
    // An argument encoder for one of a function's buffer arguments (31 at most): Metal aborts past them.
    Protocol* function = NSProtocolFromString(@"MTLFunction");
    if (function && [target conformsToProtocol:function] && [selName hasPrefix:@"newArgumentEncoderWithBufferIndex:"] && m->nargs >= 1) {
        m->argRule[0] = RULE_INDEX;
        m->argLimit[0] = 31;
        return;
    }
    BOOL isTable = NO;
    for (Protocol* p in tables) isTable = isTable || [target conformsToProtocol:p];
    Protocol* mtl4ArgTable = NSProtocolFromString(@"MTL4ArgumentTable");
    BOOL isMtl4ArgTable = mtl4ArgTable && [target conformsToProtocol:mtl4ArgTable];
    BOOL isArgEncoder = argEncoder && [target conformsToProtocol:argEncoder];
    if (!isTable && !isArgEncoder) return;
    NSArray<NSString*>* kw = [selName componentsSeparatedByString:@":"];
    NSString*           family = kw[0].lowercaseString;
    uint32_t            limit = 31;
    uint8_t             slotKind = isMtl4ArgTable ? SLOT_BUFFER : SLOT_NONE;
    if ([family containsString:@"texture"]) {
        limit = 128;
        if (isMtl4ArgTable) slotKind = SLOT_TEXTURE;
    } else if ([family containsString:@"sampler"]) {
        limit = 16;
        if (isMtl4ArgTable) slotKind = SLOT_SAMPLER;
    } else if ([family containsString:@"color"]) {
        limit = 8;
    }
    if (isArgEncoder) limit = 65536;
    for (uint32_t i = 0; i < m->nargs && i < kw.count; i++) {
        const char* t = m->type[i];
        BOOL integer = t[0] && strchr("cCsSiIlLqQ", t[0]) && t[1] == 0;
        if (integer && i > 0 && [kw[i].lowercaseString hasSuffix:@"index"]) {
            m->argRule[i] = RULE_INDEX;
            m->argLimit[i] = limit;
            m->argSlotKind[i] = slotKind;
        } else if ([kw[i] isEqualToString:@"withRange"] && !strncmp(t, "{_NSRange", 9)) {
            m->argRule[i] = RULE_RANGE;
            m->argLimit[i] = limit;
            m->argSlotKind[i] = slotKind;
        }
    }
    // Where an argument encoder writes (setArgumentBuffer:): its encoded length, or the arrayElement'th
    // stride of it, must fit in the buffer, checked once the buffer argument is known (argbuf_error).
    if (isArgEncoder && [selName isEqualToString:@"setArgumentBuffer:offset:"] && m->nargs == 2) m->argRule[1] = RULE_ARGBUF_OFFSET;
    if (isArgEncoder && [selName isEqualToString:@"setArgumentBuffer:startOffset:arrayElement:"] && m->nargs == 3) m->argRule[2] = RULE_ARGBUF_ELEMENT;
    if ([kw[0] isEqualToString:@"setThreadgroupMemoryLength"] && m->nargs > 0 && m->type[0][0] && strchr("iIlLqQ", m->type[0][0])) {
        m->argRule[0] = RULE_TG_LENGTH;
        m->argLimit[0] = (uint32_t)MTLCreateSystemDefaultDevice().maxThreadgroupMemoryLength;
    }
}

// The refusal for value argument i (the guest's bytes, m->size[i] of them), or nil if it is in bounds.
static NSString* index_error(id target, const MXMethod* m, uint32_t i, const void* v, NSString* selName) {
    uint64_t a = 0, b = 0;
    uint32_t limit = m->argLimit[i];
    if (m->argSlotKind[i] != SLOT_NONE) {
        MXArgTableBounds* tb = objc_getAssociatedObject(target, &kArgTableBoundsKey);
        if (tb) {
            uint32_t tableCap = limit;
            if (m->argSlotKind[i] == SLOT_BUFFER) tableCap = tb->maxBuffers;
            else if (m->argSlotKind[i] == SLOT_TEXTURE) tableCap = tb->maxTextures;
            else if (m->argSlotKind[i] == SLOT_SAMPLER) tableCap = tb->maxSamplers;
            if (tableCap < limit) limit = tableCap;
        }
    }
    switch (m->argRule[i]) {
    case RULE_INDEX:
        memcpy(&a, v, m->size[i] < 8 ? m->size[i] : 8);
        if (a >= limit)
            return [NSString stringWithFormat:@"-%@ argument %u: index %llu is not below %u", selName, i, a, limit];
        return nil;
    case RULE_RANGE:
        if (m->size[i] < 16) return @"bad range";
        memcpy(&a, v, 8);
        memcpy(&b, (const uint8_t*)v + 8, 8);
        if (a > limit || b > limit - a)
            return [NSString stringWithFormat:@"-%@ argument %u: range {%llu, %llu} goes past %u", selName, i, a, b, limit];
        return nil;
    case RULE_TG_LENGTH:
        memcpy(&a, v, m->size[i] < 8 ? m->size[i] : 8);
        if (a % 16 || a > limit)
            return [NSString stringWithFormat:@"-%@ argument %u: threadgroup memory length %llu is not a multiple of 16 up to %u",
                                              selName, i, a, limit];
        return nil;
    default:
        return nil;
    }
}

// Whether an argument encoder may write at start (plus element strides) of buf: Metal writes there on the CPU
// without checking, so the whole encoded struct must lie inside the buffer.
static NSString* argbuf_error(id target, id buf, uint64_t start, uint64_t element, BOOL hasElement, NSString* selName) {
    if (!buf || ![buf conformsToProtocol:@protocol(MTLBuffer)])
        return [NSString stringWithFormat:@"-%@: needs a buffer", selName];
    id<MTLArgumentEncoder> ae = target;
    uint64_t length = [(id<MTLBuffer>)buf length], enc = ae.encodedLength, align = ae.alignment ? ae.alignment : 1;
    uint64_t stride = enc % align ? enc + (align - enc % align) : enc, need = enc;
    if (hasElement) {
        if (stride && element >= UINT64_MAX / stride) return [NSString stringWithFormat:@"-%@: element %llu is too far", selName, element];
        need = (element + 1) * stride;
    }
    if (start > length || need > length - start)
        return [NSString stringWithFormat:@"-%@: %llu bytes at %llu do not fit a %llu-byte buffer", selName, need, start, length];
    return nil;
}

// Whether o may be passed where m's argument i is declared (nil always may: Metal takes nil there).
static inline BOOL arg_type_ok(MXMethod* m, uint32_t i, id o) {
    if (!o) return YES;
    if (m->expectBad[i]) return NO;
    if (m->expectProto[i]) {
        Class cls = object_getClass(o);
        if (cls == m->lastOkCls[i]) return YES;
        if (![o conformsToProtocol:m->expectProto[i]]) return NO;
        if (!m->elemProto[i] && class_conformsToProtocol(cls, m->expectProto[i])) m->lastOkCls[i] = cls;
        return YES;
    }
    if (m->expectClass[i] && ![o isKindOfClass:m->expectClass[i]]) return NO;
    if (m->elemProto[i])  // Metal sends its own messages to each element, so each must be what it expects
        for (id x in (NSArray*)o)
            if (![x conformsToProtocol:m->elemProto[i]]) return NO;
    return YES;
}

static NSString* expected_name(const MXMethod* m, uint32_t i) {
    if (m->elemProto[i]) return [NSString stringWithFormat:@"an NSArray of %@", NSStringFromProtocol(m->elemProto[i])];
    if (m->expectProto[i]) return NSStringFromProtocol(m->expectProto[i]);
    if (m->expectClass[i]) return NSStringFromClass(m->expectClass[i]);
    return @"(a type this Mac does not have)";
}

static int32_t fail(NSMutableData* out, NSString* msg) {
    [out setLength:0];
    const char* s = msg.UTF8String;
    [out appendBytes:s length:strlen(s) + 1];
    return -1;
}

static const char kMemLeaseKey = 0;

// Attached via associated object to every private Metal allocation created by MsgExec, so the
// GPU memory reservation stays held until the Metal object is actually deallocated (including
// while retained by in-flight command buffers or texture views).
@interface MXMemLease : NSObject {
@public
    msgexec_mem_release_fn releaseFn;
    void*                  user;
    uint64_t               leaseId;
}
@end

@implementation MXMemLease
- (void)dealloc {
    if (releaseFn && leaseId) releaseFn(user, leaseId);
    [super dealloc];
}
@end

static BOOL round_gpu_alloc(uint64_t raw, uint64_t* out) {
    if (raw == 0) {
        *out = 0;
        return YES;
    }
    uint64_t page = (uint64_t)getpagesize();
    if (page == 0) page = 16384;
    if (raw > UINT64_MAX - (page - 1)) return NO;
    *out = (raw + page - 1) & ~(page - 1);
    return YES;
}

// Estimates the host GPU memory bytes an MTLDevice allocation selector will consume.
// Returns NO on arithmetic overflow (treated as budget exceeded).
static BOOL estimate_device_alloc(const MXMethod* m, id target, uint64_t store[kMaxArgs][kMaxValue / 8],
                                  uint32_t nargs, uint64_t* outBytes) {
    *outBytes = 0;
    uint64_t raw = 0;
    switch (m->allocKind) {
    case ALLOC_ARG0_LEN:
        if (nargs < 1) return YES;
        memcpy(&raw, store[0], m->size[0] < 8 ? m->size[0] : 8);
        return round_gpu_alloc(raw, outBytes);
    case ALLOC_ARG1_LEN:
        if (nargs < 2) return YES;
        memcpy(&raw, store[1], m->size[1] < 8 ? m->size[1] : 8);
        return round_gpu_alloc(raw, outBytes);
    case ALLOC_HEAP_DESC: {
        if (nargs < 1) return YES;
        id desc = nil;
        memcpy(&desc, store[0], sizeof desc);
        if (!desc || ![desc isKindOfClass:[MTLHeapDescriptor class]]) return YES;
        raw = (uint64_t)[(MTLHeapDescriptor*)desc size];
        return round_gpu_alloc(raw, outBytes);
    }
    case ALLOC_TEX_DESC: {
        if (nargs < 1) return YES;
        id desc = nil;
        memcpy(&desc, store[0], sizeof desc);
        if (!desc || ![desc isKindOfClass:[MTLTextureDescriptor class]]) return YES;
        @try {
            MTLSizeAndAlign sa = [(id<MTLDevice>)target heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor*)desc];
            raw = (uint64_t)sa.size;
        } @catch (NSException* e) {
            (void)e;
            raw = 0;
        }
        return round_gpu_alloc(raw, outBytes);
    }
    case ALLOC_ACCEL_DESC: {
        if (nargs < 1) return YES;
        id desc = nil;
        memcpy(&desc, store[0], sizeof desc);
        if (!desc || ![desc isKindOfClass:[MTLAccelerationStructureDescriptor class]]) return YES;
        @try {
            MTLAccelerationStructureSizes sz =
                [(id<MTLDevice>)target accelerationStructureSizesWithDescriptor:(MTLAccelerationStructureDescriptor*)desc];
            raw = (uint64_t)sz.accelerationStructureSize;
        } @catch (NSException* e) {
            (void)e;
            raw = 0;
        }
        return round_gpu_alloc(raw, outBytes);
    }
    case ALLOC_TENSOR_DESC: {
        if (nargs < 1) return YES;
        id desc = nil;
        memcpy(&desc, store[0], sizeof desc);
        if (!desc) return YES;
        if (@available(macOS 26.0, *)) {
            if ([target respondsToSelector:@selector(tensorSizeAndAlignWithDescriptor:)]) {
                @try {
                    MTLSizeAndAlign sa = [(id<MTLDevice>)target tensorSizeAndAlignWithDescriptor:(MTLTensorDescriptor*)desc];
                    raw = (uint64_t)sa.size;
                } @catch (NSException* e) {
                    (void)e;
                    raw = 0;
                }
            }
        }
        return round_gpu_alloc(raw, outBytes);
    }
    default:
        return YES;
    }
}

void* msgexec_new(msgexec_blob_fn blob, void* user, dispatch_queue_t queue) {
    load_allowlist();
    MXContext* ctx = [[MXContext alloc] init];
    ctx->queue = [queue retain];
    ctx->blob = blob;
    ctx->evLock = OS_UNFAIR_LOCK_INIT;
    ctx->events = [[NSMutableArray alloc] init];
    ctx->openEncoders = [[NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality] retain];
    ctx->blobUser = user;
    return ctx;
}

void msgexec_set_memory_budget(void* c, uint64_t max_gpu_bytes,
                               msgexec_mem_reserve_fn reserve,
                               msgexec_mem_release_fn release, void* user) {
    if (!c) return;
    MXContext* ctx = (MXContext*)c;
    ctx->maxGpuBytes = max_gpu_bytes;
    ctx->memReserve = reserve;
    ctx->memRelease = release;
    ctx->memUser = user;
}

void msgexec_free(void* c) { [(MXContext*)c release]; }

static void reply_nil(NSMutableData* reply, BOOL want) {
    if (!want) return;
    put_u32(reply, MTLCPP_RET_VOID);
    put_bytes(reply, "", 0);
    put_u32(reply, 0);  // out-parameters
    put_u32(reply, 0);  // byte outputs
}

// The size a pointer argument's rule gives for this message (mtlcpp_wire.h).
static uint64_t mem_size(const mtlcpp_mem_rule* rule, id target, const struct Arg* args, uint32_t nargs);

enum { MX_PENDING = 1 };

// A blocking wait taken out of the batch, to run off the context's queue.
typedef struct {
    id       target;  // retained
    SEL      sel;
    int      kind;    // MXMethod.blocking
    uint64_t a0, a1;
    BOOL     want;
} MXPending;

// Runs one message; on success fills `reply` (when `want`) and returns 0. A blocking wait is not
// run here: it is described in *pend and MX_PENDING is returned.
static int32_t run_one(MXContext* ctx, Rd* r, NSMutableData* reply, BOOL want, MXPending* pend) {
    uint32_t flags = rd_u32(r);
    uint64_t recvHandle = rd_u64(r);
    uint64_t retHandle = rd_u64(r);
    uint32_t selId = rd_u32(r);
    uint32_t clsId = rd_u32(r);
    uint32_t nargs = rd_u32(r);
    if (r->bad || nargs > kMaxArgs) return fail(reply, @"malformed message");

    struct Arg args[kMaxArgs];
    for (uint32_t i = 0; i < nargs; i++) {
        args[i].kind = rd_u32(r);
        args[i].len = rd_u32(r);
        args[i].bytes = rd_bytes(r, args[i].len);
    }
    if (r->bad) return fail(reply, @"malformed arguments");

    if (want) [reply setLength:0];
    MXName* sn = name_at(ctx, selId);
    if (!sn) return fail(reply, [NSString stringWithFormat:@"undefined name id %u", selId]);

    if (flags & MTLCPP_MSG_FUNCTION) {
        id   result = nil;
        BOOL owned = NO;
        switch (sn->fn) {
        case FN_CREATE_DEVICE:
            result = MTLCreateSystemDefaultDevice();
            owned = YES;
            break;
        case FN_COPY_DEVICES:
            result = MTLCopyAllDevices();
            owned = YES;
            break;
        case FN_BLOB_BUFFER: {
            uint32_t res = 0;
            if (nargs != 1 || args[0].kind != MTLCPP_ARG_VALUE || args[0].len != 4) return fail(reply, @"bufferForBlob: bad arguments");
            memcpy(&res, args[0].bytes, 4);
            result = ctx->blob ? (id)ctx->blob(ctx->blobUser, res) : nil;
            if (!result) return fail(reply, [NSString stringWithFormat:@"no buffer for blob resource %u", res]);
            break;
        }
        case FN_DROP:
            h_remove(ctx, recvHandle);
            break;
        case FN_CONSTANT: {  // an exported constant metal-cpp declares, by name; nothing else
            if (nargs != 1 || args[0].kind != MTLCPP_ARG_CSTRING || !args[0].len || args[0].bytes[args[0].len - 1])
                return fail(reply, @"constant: bad arguments");
            const char* name = (const char*)args[0].bytes;
            BOOL        listed = NO;
            for (size_t k = 0; k < sizeof kConstants / sizeof kConstants[0] && !listed; k++) listed = !strcmp(kConstants[k], name);
            if (!listed) return fail(reply, [NSString stringWithFormat:@"constant %s is not on the allowlist", name]);
            id* addr = (id*)dlsym(RTLD_DEFAULT, name);
            result = addr ? *addr : nil;
            break;
        }
        case FN_BUF_WRITE:
        case FN_BUF_READ: {
            if (nargs != 3 ||
                args[0].kind != MTLCPP_ARG_VALUE || args[0].len != 4 ||
                args[1].kind != MTLCPP_ARG_VALUE || args[1].len != 8 ||
                args[2].kind != MTLCPP_ARG_VALUE || args[2].len != 8)
                return fail(reply, @"bufferTransfer: bad arguments");
            HSlot* e = h_find(ctx, recvHandle);
            if (!e || e->isNil || e->uninit || !e->obj || ![e->obj conformsToProtocol:@protocol(MTLBuffer)])
                return fail(reply, [NSString stringWithFormat:@"bufferTransfer: handle %llu is not an initialized MTLBuffer", recvHandle]);
            id<MTLBuffer> buf = (id<MTLBuffer>)e->obj;
            if (buf.storageMode == MTLStorageModePrivate || !buf.contents)
                return fail(reply, @"bufferTransfer: buffer is not CPU-accessible");
            uint32_t blobRes = 0;
            uint64_t off = 0, len = 0;
            memcpy(&blobRes, args[0].bytes, 4);
            memcpy(&off, args[1].bytes, 8);
            memcpy(&len, args[2].bytes, 8);
            id<MTLBuffer> blob = ctx->blob ? (id<MTLBuffer>)ctx->blob(ctx->blobUser, blobRes) : nil;
            if (!blob || !blob.contents)
                return fail(reply, [NSString stringWithFormat:@"bufferTransfer: no blob for resource %u", blobRes]);
            const uint64_t bufLen = (uint64_t)buf.length;
            const uint64_t blobLen = (uint64_t)blob.length;
            if (len > blobLen || off > bufLen || len > bufLen - off)
                return fail(reply, [NSString stringWithFormat:@"bufferTransfer: range [%llu, +%llu) out of bounds (buf=%llu, blob=%llu)",
                                                              off, len, bufLen, blobLen]);
            if (len > 0) {
                if (sn->fn == FN_BUF_WRITE) {
                    memcpy((uint8_t*)buf.contents + off, blob.contents, (size_t)len);
                } else {
                    memcpy(blob.contents, (const uint8_t*)buf.contents + off, (size_t)len);
                }
            }
            break;
        }
        default:
            return fail(reply, [NSString stringWithFormat:@"unknown function %@", sn->name]);
        }
        if (result) bind(ctx, retHandle, result, owned);
        if (want) {
            const BOOL isVoid = sn->fn == FN_DROP || sn->fn == FN_BUF_WRITE || sn->fn == FN_BUF_READ;
            put_u32(reply, isVoid ? MTLCPP_RET_VOID : MTLCPP_RET_OBJECT);
            uint32_t present = result ? 1 : 0;
            put_bytes(reply, &present, 4);
            put_u32(reply, 0);  // out-parameters
            put_u32(reply, 0);  // byte outputs
        }
        return 0;
    }

    const BOOL isClassMsg = (flags & MTLCPP_MSG_CLASS) != 0;
    MXName*    cn = isClassMsg ? name_at(ctx, clsId) : NULL;
    id         target = nil;
    BOOL       recvUninit = NO;
    if (isClassMsg) {
        if (!cn || !cn->cls) return fail(reply, [NSString stringWithFormat:@"no class %@", cn ? cn->name : @"(undefined)"]);
        target = (id)cn->cls;
    } else {
        HSlot* e = h_find(ctx, recvHandle);
        if (!e) return fail(reply, [NSString stringWithFormat:@"no object for handle %llu (-%@)", recvHandle, sn->name]);
        if (e->isNil) {  // a message to nil does nothing
            if (retHandle) h_put(ctx, retHandle, nil, YES);
            reply_nil(reply, want);
            return 0;
        }
        target = e->obj;
        recvUninit = e->uninit;
    }
    if (!sn->sel)
        return fail(reply, [NSString stringWithFormat:@"%c[%@ %@] is not allowed", isClassMsg ? '+' : '-',
                                                      isClassMsg ? cn->name : NSStringFromClass([target class]), sn->name]);
    Class     targetCls = object_getClass(target);
    MXMethod* m = (sn->lastCls == targetCls) ? sn->lastMethod : method_for(ctx, target, isClassMsg, cn, sn);
    if (!m->allowed)
        return fail(reply, [NSString stringWithFormat:@"%c[%@ %@] is not allowed", isClassMsg ? '+' : '-',
                                                      isClassMsg ? cn->name : NSStringFromClass([target class]), sn->name]);
    // +alloc gives an object that only an init* message may touch, once; init on anything else is undefined
    // behaviour in Cocoa and, with manual reference counting, a use-after-free.
    if (!isClassMsg && recvUninit != m->isInit)
        return fail(reply, [NSString stringWithFormat:@"-%@ on an %@ object is not allowed", sn->name,
                                                      recvUninit ? @"uninitialized" : @"initialized"]);
    if (!m->ms) return fail(reply, [NSString stringWithFormat:@"%@ does not respond to %@", [target class], sn->name]);
    if (m->nargs != nargs)
        return fail(reply, [NSString stringWithFormat:@"-%@ takes %u arguments, guest sent %u", sn->name, m->nargs, nargs]);
    if (m->ret == '^') return fail(reply, [NSString stringWithFormat:@"-%@ returns a host pointer; not forwarded", sn->name]);

    id       outObjs[kMaxArgs];
    id       blocks[kMaxArgs];  // host blocks made for this call, released after it
    uint32_t nblocks = 0;
    uint8_t* outBytes[kMaxArgs];  // buffers the host writes for the guest (getBytes)
    uint64_t outLen[kMaxArgs];
    id*      objArrays[kMaxArgs];  // object arrays built from handles, freed after the call
    id       temps[kMaxArgs];       // objects made for this call (dispatch data), released after
    BOOL     hasOutObj = NO, hasOutBytes = NO, hasObjArray = NO, hasTemp = NO;
    NSString* argError = nil;
#define FAIL_ARG(...)          \
    do {                       \
        argError = __VA_ARGS__; \
        goto bad_argument;     \
    } while (0)  // variadic: Objective-C message expressions contain commas
    uint64_t store[kMaxArgs][kMaxValue / 8];  // each argument's value, aligned
    void*    argp[kMaxArgs];                   // where each argument's value is
    for (uint32_t i = 0; i < nargs; i++) {
        const char* raw = m->raw[i];
        const char* t = m->type[i];
        BOOL        ok = NO;
        switch (args[i].kind) {
        case MTLCPP_ARG_OBJECT: ok = t[0] == '@' && t[1] != '?'; break;  // an object, never a block
        case MTLCPP_ARG_BLOCK: ok = !strcmp(t, "@?") && m->blockKinds[i] && args[i].len == 8; break;
        case MTLCPP_ARG_SELECTOR: ok = t[0] == ':'; break;
        // An out-parameter only where metal-cpp declares one (a single object written back), never a
        // const array or an output array, which Metal would read or fill past a single slot.
        case MTLCPP_ARG_OUTOBJ: ok = !strcmp(t, "^@") && raw[0] != 'r' && args[i].len == 8 && m->outParam[i]; break;
        // NULL for objects, selectors, classes and C strings (Cocoa raises on a bad one), and for
        // out-parameters (NSError** may be NULL). Not for other pointers, which Metal may write through.
        case MTLCPP_ARG_NULL: ok = t[0] && (strchr("@:#*", t[0]) || (t[0] == '^' && m->outParam[i])); break;
        case MTLCPP_ARG_BLOBDATA: ok = t[0] == '@' && m->blobData[i] && args[i].len == 12; break;
        case MTLCPP_ARG_OBJECTS:
            ok = raw[0] == 'r' && !strcmp(t, "^@") && m->mem[i] && mtlcpp_mem_objects(m->mem[i]) &&
                 mem_size(m->mem[i], target, args, nargs) == args[i].len;
            break;
        case MTLCPP_ARG_VALUE: ok = m->valueOK[i]; break;
        case MTLCPP_ARG_CSTRING:
            if (raw[0] != 'r') break;  // const only: the host never writes into guest bytes
            if (t[0] == '*' && !t[1]) {
                ok = args[i].len > 0 && args[i].bytes[args[i].len - 1] == 0;
            } else if (t[0] == '^' && m->mem[i] && !m->mem[i]->out && !mtlcpp_mem_objects(m->mem[i])) {
                uint64_t n = mem_size(m->mem[i], target, args, nargs);
                ok = n > 0 && n <= args[i].len;  // the guest's bytes cover what Metal reads
            }
            break;
        case MTLCPP_ARG_OUTBYTES:
            ok = !strcmp(t, "^v") && raw[0] != 'r' && m->mem[i] && m->mem[i]->out;
            break;
        case MTLCPP_ARG_OUTBLOB:
            ok = !strcmp(t, "^v") && raw[0] != 'r' && m->mem[i] && m->mem[i]->out && args[i].len == 12;
            break;
        }
        if (!ok)
            FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: kind %c does not fit type %s", sn->name, i,
                                                          (char)args[i].kind, raw]);
        argp[i] = store[i];
        switch (args[i].kind) {
        case MTLCPP_ARG_OBJECT: {
            uint64_t h = 0;
            if (args[i].len != 8) FAIL_ARG(@"bad object argument");
            memcpy(&h, args[i].bytes, 8);
            HSlot* e = h ? h_find(ctx, h) : NULL;
            if (h && !e) FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: no object for handle %llu", sn->name, i, h]);
            if (e && e->uninit) FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: the object is not initialized", sn->name, i]);
            id o = e ? e->obj : nil;  // nil for a handle whose object came back nil
            if (!arg_type_ok(m, i, o))
                FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: argument type %@ is not %@", sn->name, i,
                                                    NSStringFromClass([o class]), expected_name(m, i)]);
            memcpy(store[i], &o, sizeof o);
            break;
        }
        case MTLCPP_ARG_SELECTOR: {
            NSString* s = [[[NSString alloc] initWithBytes:args[i].bytes length:args[i].len encoding:NSUTF8StringEncoding] autorelease];
            // Naming a selector registers it with the runtime: only ones metal-cpp sends are accepted.
            if (!s || ![gSelectors containsObject:s] || denied_selector(s))
                FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: selector %@ is not one metal-cpp sends", sn->name, i, s ?: @"(bad UTF-8)"]);
            SEL       v = NSSelectorFromString(s);
            memcpy(store[i], &v, sizeof v);
            break;
        }
        case MTLCPP_ARG_CSTRING: {
            const void* p = args[i].bytes;  // the batch outlives the call
            memcpy(store[i], &p, sizeof p);
            break;
        }
        case MTLCPP_ARG_VALUE:
            if (args[i].len != m->size[i])
                FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: type %s is %lu bytes, guest sent %u", sn->name, i, t,
                                                              (unsigned long)m->size[i], args[i].len]);
            if (m->size[i] <= kMaxValue) memcpy(store[i], args[i].bytes, m->size[i]);
            else argp[i] = (void*)args[i].bytes;  // NSInvocation path only
            if (m->argRule[i] == RULE_ARGBUF_OFFSET || m->argRule[i] == RULE_ARGBUF_ELEMENT) {
                id       buf = nil;  // argument 0, decoded already (NULL leaves it nil)
                uint64_t start = 0, element = 0;
                memcpy(&buf, store[0], sizeof buf);
                BOOL hasElement = m->argRule[i] == RULE_ARGBUF_ELEMENT;
                if (hasElement && (args[1].kind != MTLCPP_ARG_VALUE || args[1].len != 8)) FAIL_ARG(@"bad startOffset");
                memcpy(&start, hasElement ? args[1].bytes : args[i].bytes, 8);
                if (hasElement) memcpy(&element, args[i].bytes, 8);
                NSString* e = argbuf_error(target, buf, start, element, hasElement, sn->name);
                if (e) FAIL_ARG(e);
            } else if (m->argRule[i]) {
                NSString* e = index_error(target, m, i, args[i].bytes, sn->name);
                if (e) FAIL_ARG(e);
            }
            break;
        case MTLCPP_ARG_OUTOBJ: {
            if (!hasOutObj) {
                memset(outObjs, 0, nargs * sizeof(id));
                hasOutObj = YES;
            }
            id* p = &outObjs[i];
            memcpy(store[i], &p, sizeof p);
            break;
        }
        case MTLCPP_ARG_NULL:
            memset(store[i], 0, sizeof(void*));
            break;
        case MTLCPP_ARG_BLOBDATA: {  // a copy of the guest blob's bytes, as the dispatch data Metal takes
            uint32_t res;
            uint64_t size;
            memcpy(&res, args[i].bytes, 4);
            memcpy(&size, args[i].bytes + 4, 8);
            id<MTLBuffer> blob = ctx->blob ? (id<MTLBuffer>)ctx->blob(ctx->blobUser, res) : nil;
            if (!blob || !size || size > blob.length)
                FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: no blob %u covering %llu bytes", sn->name, i, res, size]);
            if (!hasTemp) {
                memset(temps, 0, nargs * sizeof(id));
                hasTemp = YES;
            }
            dispatch_data_t d = dispatch_data_create(blob.contents, size, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            temps[i] = (id)d;  // already +1
            memcpy(store[i], &d, sizeof d);
            break;
        }
        case MTLCPP_ARG_OBJECTS: {
            if (!hasObjArray) {
                memset(objArrays, 0, nargs * sizeof(id*));
                hasObjArray = YES;
            }
            const uint32_t count = args[i].len / 8;
            objArrays[i] = calloc(count ? count : 1, sizeof(id));
            for (uint32_t j = 0; j < count; j++) {
                uint64_t h;
                memcpy(&h, args[i].bytes + 8 * j, 8);
                HSlot* e = h ? h_find(ctx, h) : NULL;
                if (h && !e) FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: no object for handle %llu", sn->name, i, h]);
                if (e && e->uninit) FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: an object is not initialized", sn->name, i]);
                if (e && !arg_type_ok(m, i, e->obj))
                    FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u element %u: argument type %@ is not %@", sn->name, i, j,
                                                        NSStringFromClass([e->obj class]), expected_name(m, i)]);
                objArrays[i][j] = e ? e->obj : nil;
            }
            memcpy(store[i], &objArrays[i], sizeof(void*));
            break;
        }
        case MTLCPP_ARG_OUTBYTES: {
            uint64_t n = mem_size(m->mem[i], target, args, nargs);
            if (!n || n > (3u << 20)) {  // the reply blob holds 4 MiB
                FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: %llu bytes out cannot be returned (limit 3 MiB)",
                                                              sn->name, i, n]);
            }
            if (!hasOutBytes) {
                memset(outBytes, 0, nargs * sizeof(uint8_t*));
                memset(outLen, 0, nargs * sizeof(uint64_t));
                hasOutBytes = YES;
            }
            outBytes[i] = calloc(1, n);
            outLen[i] = n;
            memcpy(store[i], &outBytes[i], sizeof(void*));
            break;
        }
        case MTLCPP_ARG_OUTBLOB: {  // too big for the reply: Metal writes into the guest's own blob
            uint32_t res;
            uint64_t size;
            memcpy(&res, args[i].bytes, 4);
            memcpy(&size, args[i].bytes + 4, 8);
            const uint64_t n = mem_size(m->mem[i], target, args, nargs);
            id<MTLBuffer>  blob = ctx->blob ? (id<MTLBuffer>)ctx->blob(ctx->blobUser, res) : nil;
            if (!n || n != size || !blob || n > blob.length)
                FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: no blob %u for %llu bytes out", sn->name, i, res, n]);
            void* p = blob.contents;
            memcpy(store[i], &p, sizeof p);
            break;
        }
        case MTLCPP_ARG_BLOCK: {
            uint64_t cb = 0;
            memcpy(&cb, args[i].bytes, 8);
            id b = make_block(ctx, cb, m->blockKinds[i], m->blockOnce[i], isClassMsg ? 0 : recvHandle,
                              m->isLibraryCompile);
            blocks[nblocks++] = b;
            memcpy(store[i], &b, sizeof b);
            break;
        }
        default:
            FAIL_ARG([NSString stringWithFormat:@"-%@ argument %u: unknown kind %u", sn->name, i, args[i].kind]);
        }
    }

    if (0) {
    bad_argument:  // undo what earlier arguments set up
        for (uint32_t j = 0; j < nblocks; j++) [blocks[j] release];
        if (hasOutBytes) for (uint32_t j = 0; j < nargs; j++) free(outBytes[j]);
        if (hasObjArray) for (uint32_t j = 0; j < nargs; j++) free(objArrays[j]);
        if (hasTemp) for (uint32_t j = 0; j < nargs; j++) [temps[j] release];
        return fail(reply, argError);
    }
#undef FAIL_ARG

    if (m->blocking && pend) {  // these take no blocks, arrays or byte buffers: nothing to undo
        // A guest could park waits that never end on the host's shared threads; bound them.
        if (ctx->waitsInFlight >= 16) return fail(reply, @"too many blocking waits in flight (16)");
        ctx->waitsInFlight++;
        pend->target = [target retain];
        pend->sel = sn->sel;
        pend->kind = m->blocking;
        pend->want = want;
        if (m->blocking == 2) {
            memcpy(&pend->a0, argp[0], 8);
            memcpy(&pend->a1, argp[1], 8);
        }
        return MX_PENDING;
    }

    // Reserve GPU memory before invoking a private MTLDevice allocation selector. If the budget
    // would be exceeded, return nil (Metal's standard allocation failure) without calling Metal.
    uint64_t allocLease = 0;
    if (m->allocKind != ALLOC_NONE && ctx->memReserve) {
        uint64_t needBytes = 0;
        BOOL     allowed = estimate_device_alloc(m, target, store, nargs, &needBytes);
        if (allowed && needBytes > 0) {
            allowed = ctx->memReserve(ctx->memUser, needBytes, &allocLease) != 0;
        }
        if (!allowed) {
            for (uint32_t i = 0; i < nblocks; i++) [blocks[i] release];
            if (hasOutBytes) for (uint32_t i = 0; i < nargs; i++) free(outBytes[i]);
            if (hasObjArray) for (uint32_t i = 0; i < nargs; i++) free(objArrays[i]);
            if (hasTemp) for (uint32_t i = 0; i < nargs; i++) [temps[i] release];
            bind(ctx, retHandle, nil, NO);
            if (want) {
                put_u32(reply, MTLCPP_RET_OBJECT);
                uint32_t present = 0;
                put_bytes(reply, &present, 4);
                uint32_t nout = 0;
                for (uint32_t i = 0; i < nargs; i++)
                    if (args[i].kind == MTLCPP_ARG_OUTOBJ) nout++;
                put_u32(reply, nout);
                for (uint32_t i = 0; i < nargs; i++) {
                    if (args[i].kind != MTLCPP_ARG_OUTOBJ) continue;
                    uint64_t h = 0;
                    memcpy(&h, args[i].bytes, 8);
                    NSError* errObj = [NSError errorWithDomain:@"metal-virtio"
                                                          code:ENOMEM
                                                      userInfo:@{NSLocalizedDescriptionKey : @"GPU memory budget exceeded"}];
                    bind(ctx, h, errObj, NO);
                    put_u32(reply, i);
                    put_u32(reply, 1);
                }
                put_u32(reply, 0);  // byte outputs
            } else {
                for (uint32_t i = 0; i < nargs; i++) {
                    if (args[i].kind != MTLCPP_ARG_OUTOBJ) continue;
                    uint64_t h = 0;
                    memcpy(&h, args[i].bytes, 8);
                    NSError* errObj = [NSError errorWithDomain:@"metal-virtio"
                                                          code:ENOMEM
                                                      userInfo:@{NSLocalizedDescriptionKey : @"GPU memory budget exceeded"}];
                    bind(ctx, h, errObj, NO);
                }
            }
            return 0;
        }
    }

    // init consumes the reference the caller owns: take the table's reference for it.
    if (m->isInit) {
        [target retain];
        h_remove(ctx, recvHandle);
    }
    uint64_t rbuf[32];  // the return value (methodReturnLength <= 256 on both paths)
    if (m->ret != 'v' && m->fastKind == FAST_NONE) memset(rbuf, 0, m->retLen <= sizeof rbuf ? m->retLen : sizeof rbuf);
    @try {
        switch (m->fastKind) {
        case FAST_V_0:
            ((void (*)(id, SEL))objc_msgSend)(target, sn->sel);
            break;
        case FAST_O_0: {
            id rObj = ((id (*)(id, SEL))objc_msgSend)(target, sn->sel);
            memcpy(rbuf, &rObj, sizeof rObj);
            break;
        }
        case FAST_V_O: {
            id a0 = nil;
            memcpy(&a0, store[0], sizeof a0);
            ((void (*)(id, SEL, id))objc_msgSend)(target, sn->sel, a0);
            break;
        }
        case FAST_V_Q: {
            uint64_t a0 = 0;
            memcpy(&a0, store[0], 8);
            ((void (*)(id, SEL, uint64_t))objc_msgSend)(target, sn->sel, a0);
            break;
        }
        case FAST_V_OQ: {
            id a0 = nil;
            uint64_t a1 = 0;
            memcpy(&a0, store[0], sizeof a0);
            memcpy(&a1, store[1], 8);
            ((void (*)(id, SEL, id, uint64_t))objc_msgSend)(target, sn->sel, a0, a1);
            break;
        }
        case FAST_V_QQ: {
            uint64_t a0 = 0, a1 = 0;
            memcpy(&a0, store[0], 8);
            memcpy(&a1, store[1], 8);
            ((void (*)(id, SEL, uint64_t, uint64_t))objc_msgSend)(target, sn->sel, a0, a1);
            break;
        }
        case FAST_V_OQQ: {
            id a0 = nil;
            uint64_t a1 = 0, a2 = 0;
            memcpy(&a0, store[0], sizeof a0);
            memcpy(&a1, store[1], 8);
            memcpy(&a2, store[2], 8);
            ((void (*)(id, SEL, id, uint64_t, uint64_t))objc_msgSend)(target, sn->sel, a0, a1, a2);
            break;
        }
        case FAST_V_PQQ: {
            const void* a0 = NULL;
            uint64_t a1 = 0, a2 = 0;
            memcpy(&a0, store[0], sizeof a0);
            memcpy(&a1, store[1], 8);
            memcpy(&a2, store[2], 8);
            ((void (*)(id, SEL, const void*, uint64_t, uint64_t))objc_msgSend)(target, sn->sel, a0, a1, a2);
            break;
        }
        case FAST_V_SIZE2: {
            MTLSize a0, a1;
            memcpy(&a0, store[0], sizeof a0);
            memcpy(&a1, store[1], sizeof a1);
            ((void (*)(id, SEL, MTLSize, MTLSize))objc_msgSend)(target, sn->sel, a0, a1);
            break;
        }
        case FAST_V_OQOQQ: {
            id a0 = nil, a2 = nil;
            uint64_t a1 = 0, a3 = 0, a4 = 0;
            memcpy(&a0, store[0], sizeof a0);
            memcpy(&a1, store[1], 8);
            memcpy(&a2, store[2], sizeof a2);
            memcpy(&a3, store[3], 8);
            memcpy(&a4, store[4], 8);
            ((void (*)(id, SEL, id, uint64_t, id, uint64_t, uint64_t))objc_msgSend)(target, sn->sel, a0, a1, a2, a3, a4);
            break;
        }
        default:
            if (m->useFFI) {
                void* av[kMaxArgs + 2];
                SEL   selv = sn->sel;
                av[0] = &target;
                av[1] = &selv;
                for (uint32_t i = 0; i < nargs; i++) av[i + 2] = argp[i];
                ffi_call(&m->cif, FFI_FN(objc_msgSend), rbuf, av);
            } else {
                NSInvocation* inv = m->inv;
                for (uint32_t i = 0; i < nargs; i++) [inv setArgument:argp[i] atIndex:i + 2];
                inv.target = target;
                [inv invoke];
                if (m->ret != 'v' && m->retLen <= sizeof rbuf) [inv getReturnValue:rbuf];
            }
            break;
        }
    } @catch (NSException* e) {
        if (allocLease && ctx->memRelease) ctx->memRelease(ctx->memUser, allocLease);
        for (uint32_t i = 0; i < nblocks; i++) [blocks[i] release];
        if (hasOutBytes) for (uint32_t i = 0; i < nargs; i++) free(outBytes[i]);
        if (hasObjArray) for (uint32_t i = 0; i < nargs; i++) free(objArrays[i]);
        if (hasTemp) for (uint32_t i = 0; i < nargs; i++) [temps[i] release];
        if (m->isInit) [target release];
        return fail(reply, [NSString stringWithFormat:@"%c[%@ %@] raised %@: %@", isClassMsg ? '+' : '-',
                                                      isClassMsg ? cn->name : NSStringFromClass([target class]), sn->name, e.name, e.reason]);
    }

    if (m->isRecommendedWorkingSet && ctx->maxGpuBytes > 0 && m->retLen == 8) {
        uint64_t ws = 0;
        memcpy(&ws, rbuf, 8);
        if (ctx->maxGpuBytes < ws) {
            ws = ctx->maxGpuBytes;
            memcpy(rbuf, &ws, 8);
        }
    }

    for (uint32_t i = 0; i < nblocks; i++) [blocks[i] release];  // Metal copied what it keeps
    if (hasObjArray) for (uint32_t i = 0; i < nargs; i++) free(objArrays[i]);
    if (hasTemp) for (uint32_t i = 0; i < nargs; i++) [temps[i] release];
    if (want) put_u32(reply, 0);  // kind, patched below
    uint32_t kind = MTLCPP_RET_VOID;
    if (m->isEndEncoding) [ctx->openEncoders removeObject:target];
    if (m->ret == '@') {
        id result = nil;
        memcpy(&result, rbuf, sizeof result);
        if (allocLease) {
            if (result && ctx->memRelease) {
                MXMemLease* ml = [[MXMemLease alloc] init];
                ml->releaseFn = ctx->memRelease;
                ml->user = ctx->memUser;
                ml->leaseId = allocLease;
                objc_setAssociatedObject(result, &kMemLeaseKey, ml, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [ml release];
            } else if (ctx->memRelease) {
                ctx->memRelease(ctx->memUser, allocLease);
            }
            allocLease = 0;
        }
        if (m->isNewArgTable && result && nargs >= 1) {
            id desc = nil;
            memcpy(&desc, store[0], sizeof desc);
            if (desc) {
                MXArgTableBounds* tb = [[MXArgTableBounds alloc] init];
                tb->maxBuffers = 31;
                tb->maxTextures = 128;
                tb->maxSamplers = 16;
                SEL sBuf = NSSelectorFromString(@"maxBufferBindCount");
                SEL sTex = NSSelectorFromString(@"maxTextureBindCount");
                SEL sSmp = NSSelectorFromString(@"maxSamplerStateBindCount");
                if ([desc respondsToSelector:sBuf]) {
                    NSUInteger v = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sBuf);
                    tb->maxBuffers = v < 31 ? (uint32_t)v : 31;
                }
                if ([desc respondsToSelector:sTex]) {
                    NSUInteger v = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sTex);
                    tb->maxTextures = v < 128 ? (uint32_t)v : 128;
                }
                if ([desc respondsToSelector:sSmp]) {
                    NSUInteger v = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sSmp);
                    tb->maxSamplers = v < 16 ? (uint32_t)v : 16;
                }
                objc_setAssociatedObject(result, &kArgTableBoundsKey, tb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [tb release];
            }
        }
        if (result && m->returnsEncoder < 0) m->returnsEncoder = [result conformsToProtocol:@protocol(MTLCommandEncoder)] ? 1 : 0;
        if (result && m->returnsEncoder == 1) [ctx->openEncoders addObject:result];
        bind(ctx, retHandle, result, m->owned);
        if (m->isAlloc && result && retHandle) {
            HSlot* s = h_find(ctx, retHandle);
            if (s) s->uninit = YES;
        }
        kind = MTLCPP_RET_OBJECT | (m->constant && !result ? MTLCPP_RET_CONSTANT : 0);
        uint32_t present = result ? 1 : 0;
        if (want) put_bytes(reply, &present, 4);
    } else if (m->ret == '*') {
        const char* s = NULL;
        memcpy(&s, rbuf, sizeof s);
        kind = MTLCPP_RET_CSTRING;
        if (want) put_bytes(reply, s ? s : "", s ? (uint32_t)strlen(s) + 1 : 1);
    } else if (m->ret != 'v') {
        if (m->retLen > sizeof rbuf) return fail(reply, @"return value too large");
        kind = MTLCPP_RET_VALUE | (m->constant ? MTLCPP_RET_CONSTANT : 0);
        if (want) put_bytes(reply, rbuf, (uint32_t)m->retLen);
    } else if (want) {
        put_bytes(reply, "", 0);
    }

    // Out-parameters (NSError** and friends): bind what came back to the guest's handles.
    if (hasOutObj) {
        uint32_t nout = 0;
        for (uint32_t i = 0; i < nargs; i++)
            if (args[i].kind == MTLCPP_ARG_OUTOBJ) nout++;
        if (want) put_u32(reply, nout);
        for (uint32_t i = 0; i < nargs; i++) {
            if (args[i].kind != MTLCPP_ARG_OUTOBJ) continue;
            uint64_t h = 0;
            memcpy(&h, args[i].bytes, 8);
            id outObj = outObjs[i];
            if (m->isLibraryCompile && outObj && [outObj isKindOfClass:[NSError class]]) {
                outObj = sanitize_compile_error((NSError*)outObj);
            }
            bind(ctx, h, outObj, NO);
            if (want) {
                put_u32(reply, i);
                put_u32(reply, outObj ? 1 : 0);
            }
        }
    } else if (want) {
        put_u32(reply, 0);
    }
    if (hasOutBytes) {
        uint32_t nbytes = 0;
        for (uint32_t i = 0; i < nargs; i++)
            if (outBytes[i]) nbytes++;
        if (want) put_u32(reply, nbytes);
        for (uint32_t i = 0; i < nargs; i++) {
            if (!outBytes[i]) continue;
            if (want) {
                put_u32(reply, i);
                put_bytes(reply, outBytes[i], (uint32_t)outLen[i]);
            }
            free(outBytes[i]);
        }
    } else if (want) {
        put_u32(reply, 0);
    }
    if (want) {
        uint32_t* k = (uint32_t*)reply.mutableBytes;
        k[0] = kind;
    }
    return 0;
}

// A batch in progress: it can stop at a blocking wait and continue on the queue afterwards.
@interface MXBatch : NSObject {
@public
    NSData*          body;  // a copy: the batch can outlive the caller's buffer
    Rd               r;
    uint32_t         count, next, flags;
    NSMutableData*   reply;
    msgexec_done_fn  done;
    void*            user;
}
@end

@implementation MXBatch
- (void)dealloc {
    [body release];
    [reply release];
    [super dealloc];
}
@end

static void batch_finish(MXContext* ctx, MXBatch* b, int32_t err) {
    if (err && (b->flags & MTLCPP_BATCH_ASYNC) && !ctx->stickyError)
        ctx->stickyError = [[NSString alloc] initWithUTF8String:(const char*)b->reply.bytes];
    if (!err) {  // events posted so far: the guest runs them before a wait returns
        os_unfair_lock_lock(&ctx->evLock);
        uint64_t posted = ctx->eventsPosted;
        os_unfair_lock_unlock(&ctx->evLock);
        [b->reply appendBytes:&posted length:8];
    }
    b->done(b->user, err, b->reply.bytes, b->reply.length);
}

// A wait that is already satisfied (the GPU finished before the guest asked) returns at once:
// finish it here rather than on another thread and back. One check, no polling: polling the
// command buffer's status in a loop slowed the GPU path down (measured: dispatch rate 1.09 to
// 0.72 M/s with a 200 µs poll).
static BOOL ready_now(const MXPending* p) {
    if (p->kind == 1) {
        MTLCommandBufferStatus st = [(id<MTLCommandBuffer>)p->target status];
        if (st >= MTLCommandBufferStatusCompleted) return YES;
        return st >= MTLCommandBufferStatusScheduled && p->sel == @selector(waitUntilScheduled);
    }
    return [(id<MTLSharedEvent>)p->target signaledValue] >= p->a0;
}

// Writes the reply for a finished wait (when it is the batch's last message).
static void reply_wait(NSMutableData* reply, const MXPending* p, BOOL result) {
    if (!p->want) return;
    [reply setLength:0];
    put_u32(reply, p->kind == 2 ? MTLCPP_RET_VALUE : MTLCPP_RET_VOID);
    if (p->kind == 2) put_bytes(reply, &result, 1);
    else put_bytes(reply, "", 0);
    put_u32(reply, 0);  // out-parameters
    put_u32(reply, 0);  // byte outputs
}

static void batch_continue(MXContext* ctx, MXBatch* b) {
    int32_t err = 0;
    @autoreleasepool {
        while (b->next < b->count && err == 0) {
            MXPending p = {0};
            err = run_one(ctx, &b->r, b->reply, b->next + 1 == b->count, &p);
            b->next++;
            if (err != MX_PENDING) continue;
            if (ready_now(&p)) {  // finish it here: the call returns at once
                BOOL result = NO;
                err = 0;
                @try {
                    if (p.kind == 1) ((void (*)(id, SEL))objc_msgSend)(p.target, p.sel);
                    else result = ((BOOL (*)(id, SEL, uint64_t, uint64_t))objc_msgSend)(p.target, p.sel, p.a0, p.a1);
                    reply_wait(b->reply, &p, result);
                } @catch (NSException* e) {
                    err = fail(b->reply, [NSString stringWithFormat:@"-%s raised %@: %@", sel_getName(p.sel), e.name, e.reason]);
                }
                [p.target release];
                ctx->waitsInFlight--;
                continue;
            }
            // The wait runs on a global queue; the rest of the batch continues on the context's queue
            // after it. Copy any remaining unparsed bytes so the batch can outlive the caller's buffer.
            if (!b->body && b->r.p < b->r.end) {
                size_t rem = (size_t)(b->r.end - b->r.p);
                b->body = [[NSData alloc] initWithBytes:b->r.p length:rem];
                b->r.p = b->body.bytes;
                b->r.end = (const uint8_t*)b->body.bytes + rem;
            }
            [b retain];
            [ctx retain];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                BOOL      result = NO;
                NSString* raised = nil;
                @try {
                    if (p.kind == 1) ((void (*)(id, SEL))objc_msgSend)(p.target, p.sel);
                    else result = ((BOOL (*)(id, SEL, uint64_t, uint64_t))objc_msgSend)(p.target, p.sel, p.a0, p.a1);
                } @catch (NSException* e) {
                    raised = [[NSString alloc] initWithFormat:@"-%s raised %@: %@", sel_getName(p.sel), e.name, e.reason];
                }
                [p.target release];
                dispatch_async(ctx->queue, ^{
                    ctx->waitsInFlight--;
                    @autoreleasepool {
                        if (raised) {
                            batch_finish(ctx, b, fail(b->reply, raised));
                            [raised release];
                        } else {
                            reply_wait(b->reply, &p, result);
                            batch_continue(ctx, b);
                        }
                    }
                    [b release];
                    [ctx release];
                });
            });
            return;
        }
    }
    batch_finish(ctx, b, err);
}

void msgexec_run(void* c, const uint8_t* body, size_t len, msgexec_done_fn done, void* user) {
    MXContext* ctx = (MXContext*)c;
    MXBatch*   b = [[MXBatch alloc] init];
    b->reply = [[NSMutableData alloc] init];
    b->done = done;
    b->user = user;
    b->r = (Rd){body, body + len, 0};
    @autoreleasepool {
        b->flags = rd_u32(&b->r);
        uint32_t ndefs = rd_u32(&b->r);
        for (uint32_t i = 0; i < ndefs && !b->r.bad; i++) {
            uint32_t       id = rd_u32(&b->r);
            uint32_t       n = rd_u32(&b->r);
            const uint8_t* nb = rd_bytes(&b->r, n);
            if (nb) define_name(ctx, id, nb, n);
        }
        b->count = rd_u32(&b->r);
        if (b->r.bad || b->count == 0) {
            batch_finish(ctx, b, fail(b->reply, @"malformed batch"));
        } else if (ctx->stickyError) {
            // An earlier batch the guest did not wait for failed: skip until a waited-for batch reports it.
            int32_t err = fail(b->reply, [NSString stringWithFormat:@"earlier batch failed: %@", ctx->stickyError]);
            if (!(b->flags & MTLCPP_BATCH_ASYNC)) {
                [ctx->stickyError release];
                ctx->stickyError = nil;
            }
            batch_finish(ctx, b, err);
        } else {
            batch_continue(ctx, b);
        }
    }
    [b release];
}
