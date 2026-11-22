// Guest runtime for Apple's metal-cpp on Linux. See mtlcpp_runtime.h.
#include "mtlcpp_runtime.h"

#include <time.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

// ---- selectors and classes ----------------------------------------------------------------------

struct objc_selector {
    const char* name;
};

enum : uint32_t { kMagicObject = 0x4a424f4d, kMagicClass = 0x534c434d };  // "MOBJ", "MCLS"

// Class objects (returned by objc_lookUpClass) and instance proxies share the leading fields, so
// the dispatcher can tell them apart from the receiver pointer alone.
struct objc_class {
    Class       isa;
    uint32_t    magic;
    const char* objc_name;  // "MTLComputePipelineDescriptor"
    const char* cxx_name;   // "MTL::ComputePipelineDescriptor"
};

namespace {

struct Proxy {
    Class                isa;
    uint32_t             magic;
    uint64_t             handle;
    const char*          cxx_class;
    std::atomic<int32_t> refs;
    void*                memory;     // guest mapping of a shared buffer's contents
    uint64_t             length;
    int64_t              status;     // final command buffer status, -1 until known
    const char*          constant;   // an exported constant's name: resolved on first use, never freed
};

std::mutex g_lock;

template <class T>
T& leak() {
    return *new T();  // runtime tables live for the whole process
}

std::unordered_map<uint64_t, Proxy*>& live_proxies() { static auto& m = leak<std::unordered_map<uint64_t, Proxy*>>(); return m; }
std::unordered_map<std::string, objc_selector*>& selectors() { static auto& m = leak<std::unordered_map<std::string, objc_selector*>>(); return m; }
std::unordered_map<std::string, objc_class*>&    classes()   { static auto& m = leak<std::unordered_map<std::string, objc_class*>>(); return m; }

const char* intern(const std::string& s) {
    static std::mutex m;
    std::lock_guard<std::mutex> g(m);
    static auto& pool = leak<std::unordered_map<std::string, const char*>>();
    auto it = pool.find(s);
    if (it != pool.end()) return it->second;
    char* p = strdup(s.c_str());
    pool.emplace(s, p);
    return p;
}

// ObjC class name -> metal-cpp C++ class name.
std::string cxx_name_for(const std::string& objc) {
    static const char* prefixes[][2] = {{"MTLFX", "MTLFX::"}, {"MTL4", "MTL4::"}, {"MTL", "MTL::"},
                                        {"NS", "NS::"}, {"CA", "CA::"}};
    for (auto& p : prefixes)
        if (objc.rfind(p[0], 0) == 0) return p[1] + objc.substr(strlen(p[0]));
    return objc;
}

// ---- signature table index ----------------------------------------------------------------------

int arg_kinds(const char* args, const char* out[MTLCPP_MAX_ARGS]);

struct Kinds {
    int         n;
    const char* k[MTLCPP_MAX_ARGS];
};

struct Index {
    std::unordered_map<std::string, const mtlcpp_sig*>              by_key;    // "cls|sel|c"
    std::unordered_map<std::string, std::vector<const mtlcpp_sig*>> by_sel;
    std::unordered_map<std::string, std::string>                    parent;
    std::unordered_map<const mtlcpp_sig*, Kinds>                    kinds;     // parsed argument kinds
    Index() {
        for (const auto& s : mtlcpp_sigs) {
            by_key[std::string(s.cls) + "|" + s.selector + "|" + (s.is_class ? "c" : "i")] = &s;
            by_sel[s.selector].push_back(&s);
            Kinds k;
            k.n = arg_kinds(s.args, k.k);
            kinds.emplace(&s, k);
        }
        for (const auto& b : mtlcpp_bases) parent[b.cls] = b.parent;
    }
};

const Index& index() {
    static const Index& i = leak<Index>();
    return i;
}

bool same_shape(const mtlcpp_sig* a, const mtlcpp_sig* b) {
    return !strcmp(a->ret, b->ret) && !strcmp(a->args, b->args);
}

mtlcpp_backend_fn g_backend = nullptr;
void*             g_backend_ctx = nullptr;
std::atomic<uint64_t> g_next_handle{1};

// ---- argument decoding (AAPCS64, Linux) ---------------------------------------------------------

struct ArgCursor {
    mtlcpp_regs* r;
    int          ngrn;  // next general register
    int          nsrn;  // next SIMD/FP register
    uint8_t*     stack;

    uint64_t gpr() {
        if (ngrn < 8) return r->x[ngrn++];
        uint64_t v;
        memcpy(&v, stack, 8);
        stack += 8;
        return v;
    }
    void fpr(void* out, size_t n) {  // n = 4 or 8
        if (nsrn < 8) {
            memcpy(out, r->v[nsrn++], n);
            return;
        }
        memcpy(out, stack, n);
        stack += 8;
    }
};

const mtlcpp_struct* struct_of(const char* kind) {
    if (kind[0] != '{') return nullptr;
    int n = atoi(kind + 1);
    if (n < 0 || n >= (int)(sizeof(mtlcpp_structs) / sizeof(mtlcpp_structs[0]))) return nullptr;
    return &mtlcpp_structs[n];
}

size_t int_width(char k) {
    switch (k) {
    case 'B': case 'c': case 'C': return 1;
    case 's': case 'S': return 2;
    case 'i': case 'I': return 4;
    default: return 8;
    }
}

void decode_arg(ArgCursor& c, const char* kind, mtlcpp_val* out) {
    out->kind = kind;
    const char k = kind[0];
    if (k == 'f' || k == 'd') {
        out->size = k == 'f' ? 4 : 8;
        c.fpr(out->data, out->size);
        return;
    }
    if (const mtlcpp_struct* s = struct_of(kind)) {
        out->size = s->size;
        size_t m = strlen(s->fields);
        if (s->hfa != '0' && m <= 4) {  // homogeneous float aggregate: one v register per member
            size_t w = s->hfa == 'f' ? 4 : 8;
            if (c.nsrn + (int)m <= 8) {
                for (size_t i = 0; i < m; i++) memcpy(out->data + i * w, c.r->v[c.nsrn++], w);
            } else {
                c.nsrn = 8;
                memcpy(out->data, c.stack, s->size);
                c.stack += (s->size + 7) & ~size_t(7);
            }
            return;
        }
        if (s->size > 16) {  // passed by reference
            const void* p = (const void*)c.gpr();
            memcpy(out->data, p, s->size);
            return;
        }
        int regs = (int)((s->size + 7) / 8);
        if (c.ngrn + regs <= 8) {
            uint64_t tmp[2] = {0, 0};
            for (int i = 0; i < regs; i++) tmp[i] = c.r->x[c.ngrn++];
            memcpy(out->data, tmp, s->size);
        } else {
            c.ngrn = 8;
            memcpy(out->data, c.stack, s->size);
            c.stack += (size_t)regs * 8;
        }
        return;
    }
    uint64_t v = c.gpr();
    switch (k) {
    case '@': {
        out->size = 8;
        out->ptr = (const void*)v;
        uint64_t h = v ? mtlcpp_handle_resolved((const void*)v) : 0;
        memcpy(out->data, &h, 8);
        return;
    }
    case ':':
        out->size = 0;
        out->ptr = v ? ((const objc_selector*)v)->name : nullptr;
        return;
    case '*': case '^': case '?': case '[':
        out->size = 8;
        out->ptr = (const void*)v;
        memcpy(out->data, &v, 8);
        return;
    default:
        out->size = (uint16_t)int_width(k);
        memcpy(out->data, &v, out->size);
        return;
    }
}

// ---- result encoding ------------------------------------------------------------------------------

void encode_result(mtlcpp_regs* r, const mtlcpp_sig* sig, const mtlcpp_call& call, const mtlcpp_val& ret, const char* ret_cls) {
    const char* kind = sig->ret;
    const char  k = kind[0];
    memset(r->v[0], 0, sizeof(r->v[0]) * 4);
    r->x[0] = r->x[1] = 0;
    if (k == 'v') return;
    if (k == 'f' || k == 'd') {
        memcpy(r->v[0], ret.data, k == 'f' ? 4 : 8);
        return;
    }
    if (const mtlcpp_struct* s = struct_of(kind)) {
        size_t m = strlen(s->fields);
        if (s->hfa != '0' && m <= 4) {
            size_t w = s->hfa == 'f' ? 4 : 8;
            for (size_t i = 0; i < m; i++) memcpy(r->v[i], ret.data + i * w, w);
        } else if (s->size > 16 || r->stret) {
            memcpy((void*)(r->stret ? r->x[0] : r->x[8]), ret.data, s->size);
        } else {
            uint64_t tmp[2] = {0, 0};
            memcpy(tmp, ret.data, s->size);
            r->x[0] = tmp[0];
            r->x[1] = tmp[1];
        }
        return;
    }
    if (k == '@') {
        if (ret.ptr) {
            r->x[0] = (uint64_t)ret.ptr;
            return;
        }
        uint64_t present = 0;
        memcpy(&present, ret.data, 8);
        r->x[0] = present ? (uint64_t)mtlcpp_proxy(call.ret_handle, ret_cls) : 0;
        return;
    }
    if (k == '*' || k == '^' || k == ':') {
        r->x[0] = (uint64_t)ret.ptr;
        return;
    }
    uint64_t v = 0;
    memcpy(&v, ret.data, int_width(k));
    r->x[0] = v;
}

// Split the table's space-separated argument kinds.
int arg_kinds(const char* args, const char* out[MTLCPP_MAX_ARGS]) {
    static thread_local std::vector<std::string> store;
    store.clear();
    for (const char* p = args; *p;) {
        while (*p == ' ') p++;
        const char* q = p;
        while (*q && *q != ' ') q++;
        if (q > p) store.emplace_back(p, q);
        p = q;
    }
    int n = 0;
    for (auto& s : store) {
        if (n == MTLCPP_MAX_ARGS) break;
        out[n++] = intern(s);
    }
    return n;
}

// Signature lookups by (receiver class, selector) are cached per thread. Both pointers are
// interned (proxy and class names, selector names), so the pointers identify the strings.
struct LookupKey {
    const char* cls;
    const char* sel;
    int         is_class;
    bool operator==(const LookupKey& o) const { return cls == o.cls && sel == o.sel && is_class == o.is_class; }
};
struct LookupHash {
    size_t operator()(const LookupKey& k) const {
        return std::hash<const void*>()(k.cls) * 31 + std::hash<const void*>()(k.sel) * 7 + (size_t)k.is_class;
    }
};

// Everything a call needs about its (class, selector): the signature, its argument kinds, and a
// slot the backend fills with its own per-pair data.
struct Resolved {
    const mtlcpp_sig* sig;
    Kinds             kinds;
    void*             backend;
};

const Resolved* resolve(const char* cls, const char* sel, int is_class) {
    // A direct-mapped cache in front of the map: one probe on the hot path.
    struct Line {
        const char*     cls;
        const char*     sel;
        int             is_class;
        const Resolved* r;
    };
    thread_local Line                                                       lines[4096];
    thread_local std::unordered_map<LookupKey, const Resolved*, LookupHash> all;
    const size_t h = (((uintptr_t)cls >> 4) * 31 + ((uintptr_t)sel >> 4) + (size_t)is_class) & 4095;
    Line&        l = lines[h];
    if (l.r && l.cls == cls && l.sel == sel && l.is_class == is_class) return l.r;
    LookupKey key{cls, sel, is_class};
    auto      it = all.find(key);
    const Resolved* r;
    if (it != all.end()) {
        r = it->second;
    } else {
        auto* n = new Resolved{mtlcpp_lookup(cls, sel, is_class), {}, nullptr};  // lives for the process
        if (n->sig) {
            const Index& ix = index();
            auto         kt = ix.kinds.find(n->sig);
            if (kt != ix.kinds.end()) n->kinds = kt->second;
            else n->kinds.n = arg_kinds(n->sig->args, n->kinds.k);
        }
        all.emplace(key, n);
        r = n;
    }
    l = Line{cls, sel, is_class, r};
    return r;
}

}  // namespace

extern "C" {
mtlcpp_stats_t mtlcpp_stats;
int            mtlcpp_stats_on = getenv("MTLCPP_STATS") ? (atoi(getenv("MTLCPP_STATS")) > 1 ? 2 : 1) : 0;  // 2: by selector

double mtlcpp_now_us(void) {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}
}

// ---- public API ---------------------------------------------------------------------------------

extern "C" {

SEL sel_registerName(const char* str) {
    std::lock_guard<std::mutex> g(g_lock);
    auto& m = selectors();
    auto  it = m.find(str);
    if (it != m.end()) return it->second;
    auto* s = new objc_selector{intern(str)};
    m.emplace(str, s);
    return s;
}

const char* sel_getName(SEL sel) { return sel ? sel->name : nullptr; }

Class objc_lookUpClass(const char* name) {
    std::lock_guard<std::mutex> g(g_lock);
    auto& m = classes();
    auto  it = m.find(name);
    if (it != m.end()) return it->second;
    auto* c = new objc_class{nullptr, kMagicClass, intern(name), intern(cxx_name_for(name))};  // never freed
    m.emplace(name, c);
    return c;
}

const char* class_getName(Class cls) { return cls ? cls->objc_name : nullptr; }

Protocol* objc_getProtocol(const char* name) {
    // Protocols are only compared and passed through; a stable object per name is enough.
    return (Protocol*)objc_lookUpClass(name);
}

void mtlcpp_set_backend(mtlcpp_backend_fn fn, void* ctx) {
    g_backend = fn;
    g_backend_ctx = ctx;
}

id mtlcpp_proxy(uint64_t handle, const char* cxx_class) {
    std::lock_guard<std::mutex> g(g_lock);
    auto* p = new Proxy{nullptr, kMagicObject, handle, intern(cxx_class), {1}, nullptr, 0, -1, nullptr};
    if (handle) live_proxies()[handle] = p;
    return (id)p;
}

void mtlcpp_proxy_free(const void* obj) {
    auto* p = (Proxy*)obj;
    if (!p || p->magic != kMagicObject || p->constant) return;
    {
        std::lock_guard<std::mutex> g(g_lock);
        auto it = live_proxies().find(p->handle);
        if (it != live_proxies().end() && it->second == p) live_proxies().erase(it);
    }
    p->magic = 0;  // a stale pointer no longer reads as a proxy
    delete p;
}

id mtlcpp_proxy_lookup(uint64_t handle) {
    std::lock_guard<std::mutex> g(g_lock);
    auto it = live_proxies().find(handle);
    return it == live_proxies().end() ? nullptr : (id)it->second;
}

int mtlcpp_proxy_ref(const void* obj, int delta) {
    auto* p = (Proxy*)obj;
    if (!p || p->magic != kMagicObject) return 1;
    return p->refs.fetch_add(delta) + delta;
}

void mtlcpp_proxy_set_memory(const void* obj, void* mem, uint64_t len) {
    auto* p = (Proxy*)obj;
    if (!p || p->magic != kMagicObject) return;
    p->memory = mem;
    p->length = len;
}

void* mtlcpp_proxy_memory(const void* obj, uint64_t* len) {
    auto* p = (const Proxy*)obj;
    if (!p || p->magic != kMagicObject || !p->memory) return nullptr;
    if (len) *len = p->length;
    return p->memory;
}

uint64_t mtlcpp_new_handle(void) { return g_next_handle++; }

void mtlcpp_proxy_set_aux(const void* obj, int64_t status) {
    auto* p = (Proxy*)obj;
    if (p && p->magic == kMagicObject) p->status = status;
}

int64_t mtlcpp_proxy_aux(const void* obj) {
    auto* p = (const Proxy*)obj;
    return p && p->magic == kMagicObject ? p->status : -1;
}

uint64_t mtlcpp_handle(const void* obj) {
    auto* p = (const Proxy*)obj;
    return p && p->magic == kMagicObject ? p->handle : 0;
}

const char* mtlcpp_class_of(const void* obj) {
    auto* p = (const Proxy*)obj;
    if (!p) return nullptr;
    if (p->magic == kMagicObject) return p->cxx_class;
    if (p->magic == kMagicClass) return ((const objc_class*)obj)->cxx_name;
    return nullptr;
}

const mtlcpp_struct* mtlcpp_struct_info(const char* kind) { return struct_of(kind); }

const mtlcpp_sig* mtlcpp_lookup(const char* cxx_class, const char* selector, int is_class) {
    const Index& ix = index();
    const char*  suffix = is_class ? "|c" : "|i";
    // Walk the receiver's class chain, then metal-cpp's shared base templates.
    std::string cls = cxx_class ? cxx_class : "";
    for (int depth = 0; !cls.empty() && depth < 16; depth++) {
        auto it = ix.by_key.find(cls + "|" + selector + suffix);
        if (it != ix.by_key.end()) return it->second;
        auto p = ix.parent.find(cls);
        cls = p == ix.parent.end() ? "" : p->second;
    }
    for (const char* base : {"NS::Referencing", "NS::Copying", "NS::SecureCoding", "NS::Object"}) {
        auto it = ix.by_key.find(std::string(base) + "|" + selector + suffix);
        if (it != ix.by_key.end()) return it->second;
    }
    // A receiver known only as a generic object: fine when every class agrees on the signature.
    auto it = ix.by_sel.find(selector);
    if (it == ix.by_sel.end()) return nullptr;
    const mtlcpp_sig* first = nullptr;
    for (const mtlcpp_sig* s : it->second) {
        if (s->is_class != is_class) continue;
        if (!first) first = s;
        else if (!same_shape(first, s)) return nullptr;
    }
    return first;
}

static void dispatch(mtlcpp_regs* r);

void mtlcpp_dispatch(mtlcpp_regs* r) {
    if (!mtlcpp_stats_on) return dispatch(r);
    const double t0 = mtlcpp_now_us();
    dispatch(r);
    mtlcpp_stats.messages++;
    mtlcpp_stats.dispatch_us += mtlcpp_now_us() - t0;
}

static void dispatch(mtlcpp_regs* r) {
    const int   gi = r->stret ? 1 : 0;
    const void* self = (const void*)r->x[gi];
    const SEL   sel = (SEL)r->x[gi + 1];
    if (!self || !sel) {  // messages to nil return zero
        r->x[0] = r->x[1] = 0;
        memset(r->v[0], 0, sizeof(r->v[0]) * 4);
        return;
    }
    const uint32_t magic = ((const Proxy*)self)->magic;
    const int      is_class = magic == kMagicClass;
    const char*    cls = mtlcpp_class_of(self);
    const Resolved*   res = resolve(cls, sel->name, is_class);
    const mtlcpp_sig* sig = res->sig;
    if (!sig) {
        fprintf(stderr, "mtlcpp: no signature for %c[%s %s]\n", is_class ? '+' : '-', cls ? cls : "?", sel->name);
        r->x[0] = r->x[1] = 0;
        memset(r->v[0], 0, sizeof(r->v[0]) * 4);
        return;
    }

    mtlcpp_call call{};
    call.sig = sig;
    call.selector = sel->name;
    call.receiver_class = is_class ? ((const objc_class*)self)->objc_name : cls;
    call.is_class = is_class;
    call.receiver = is_class ? 0 : mtlcpp_handle_resolved(self);
    call.receiver_obj = self;
    if (sig->ret[0] == '@') call.ret_handle = g_next_handle++;

    call.backend_slot = const_cast<void**>(&res->backend);
    call.nargs = res->kinds.n;
    ArgCursor cur{r, gi + 2, 0, (uint8_t*)r->stack};
    for (int i = 0; i < call.nargs; i++) decode_arg(cur, res->kinds.k[i], &call.args[i]);

    mtlcpp_val ret{};
    ret.kind = sig->ret;
    mtlcpp_backend_fn backend = g_backend ? g_backend : mtlcpp_virtio_backend;
    if (backend(&call, &ret, g_backend_ctx) != 0) {
        memset(&ret, 0, sizeof(ret));
        ret.kind = sig->ret;
    }
    encode_result(r, sig, call, ret, mtlcpp_result_class(&call));
}

// Methods declared on NS::Object (alloc, init, copy...) return the receiver's own class.
const char* mtlcpp_result_class(const mtlcpp_call* c) {
    if (c->sig && c->sig->ret_cls[0]) return c->sig->ret_cls;
    const char* s = c->selector;
    const char* cls = c->receiver_obj ? mtlcpp_class_of(c->receiver_obj) : nullptr;
    bool same = !strcmp(s, "alloc") || !strncmp(s, "init", 4) || !strcmp(s, "copy") || !strcmp(s, "retain") ||
                !strcmp(s, "autorelease");
    return same && cls ? cls : "NS::Object";
}

id mtlcpp_result_proxy(const mtlcpp_call* c) { return mtlcpp_proxy(c->ret_handle, mtlcpp_result_class(c)); }

// ---- the C functions metal-cpp declares in MTLDevice.hpp ----------------------------------------
// They go through the backend like messages, with a receiver class of "" and the function's name
// as the selector, so the host can tell them apart.

static void* c_function_object(const char* name, const char* ret_cls) {
    static const mtlcpp_sig sigs[] = {
        {"", "MTLCreateSystemDefaultDevice", "@", "", MTLCPP_SYNC, 1, "MTL::Device"},
        {"", "MTLCopyAllDevices", "@", "", MTLCPP_SYNC, 1, "NS::Array"},
    };
    const mtlcpp_sig* sig = nullptr;
    for (const auto& s : sigs)
        if (!strcmp(s.selector, name)) sig = &s;
    if (!sig) return nullptr;
    mtlcpp_backend_fn backend = g_backend ? g_backend : mtlcpp_virtio_backend;
    mtlcpp_call call{};
    call.sig = sig;
    call.selector = sig->selector;
    call.receiver_class = "";
    call.is_class = 1;
    call.ret_handle = g_next_handle++;
    mtlcpp_val ret{};
    ret.kind = sig->ret;
    if (backend(&call, &ret, g_backend_ctx) != 0) return nullptr;
    uint64_t present = 0;
    memcpy(&present, ret.data, 8);
    return present ? (void*)mtlcpp_proxy(call.ret_handle, ret_cls) : nullptr;
}

void* MTLCreateSystemDefaultDevice(void) { return c_function_object("MTLCreateSystemDefaultDevice", "MTL::Device"); }

void* MTLCopyAllDevices(void) { return c_function_object("MTLCopyAllDevices", "NS::Array"); }

// ---- metal-cpp's exported constants (generated: mtlcpp_consts.inc) ------------------------------
// Object constants are static proxies with handle 0 and their name; the first message that uses one
// asks the host for the object by name. They are constant-initialized, so metal-cpp's own static
// initializers can read them in any order, and they are never freed.

#define MTLCPP_OBJECT_CONSTANT(name)                                                                   \
    static Proxy  k_const_##name = {nullptr, kMagicObject, 0, "NS::String", {1 << 30}, nullptr, 0, -1, #name}; \
    extern "C" __attribute__((visibility("default"))) const void* const name = &k_const_##name;
#define MTLCPP_INT_CONSTANT(name, value) extern "C" __attribute__((visibility("default"))) const long name = value;
#include "mtlcpp_consts.inc"
#undef MTLCPP_OBJECT_CONSTANT
#undef MTLCPP_INT_CONSTANT

uint64_t mtlcpp_handle_resolved(const void* obj) {
    auto* p = (Proxy*)obj;
    if (!p || p->magic != kMagicObject) return 0;
    if (p->handle || !p->constant) return p->handle;
    static std::mutex m;
    std::lock_guard<std::mutex> g(m);
    if (p->handle) return p->handle;
    static const mtlcpp_sig sig = {"", "__mtlcpp_constant", "@", "*", MTLCPP_SYNC, 1, "NS::String"};
    mtlcpp_call call{};
    call.sig = &sig;
    call.selector = sig.selector;
    call.receiver_class = "";
    call.is_class = 1;
    call.ret_handle = g_next_handle++;
    call.nargs = 1;
    call.args[0].kind = "*";
    call.args[0].ptr = p->constant;
    mtlcpp_val ret{};
    ret.kind = sig.ret;
    mtlcpp_backend_fn backend = g_backend ? g_backend : mtlcpp_virtio_backend;
    uint64_t present = 0;
    if (backend(&call, &ret, g_backend_ctx) == 0) memcpy(&present, ret.data, 8);
    if (!present) return 0;  // nil on the host too: messages to it do nothing
    p->handle = call.ret_handle;
    std::lock_guard<std::mutex> lg(g_lock);
    live_proxies()[p->handle] = p;
    return p->handle;
}

// Device hot-plug notifications don't exist in the guest: report the devices, register nothing.
void* MTLCopyAllDevicesWithObserver(void** observer, void* /* handler block */) {
    if (observer) *observer = nullptr;
    return MTLCopyAllDevices();
}

void MTLRemoveDeviceObserver(const void* /* observer */) {}

}  // extern "C"
