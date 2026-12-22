// The guest's metal-cpp transport over the virtio-gpu Metal context (capset 24, protocol v2 plus
// MTLV_OP_MSG_BATCH). Calls that return nothing are queued and sent with the next call that needs
// an answer, in order, as one ring-1 query; the host runs the batch and replies for its last
// message. Lifetime (retain/release), shared buffers (blobs mapped into the guest) and autorelease
// pools are handled here, not forwarded.
#include <fcntl.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <Block.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include <drm/drm.h>
#include <drm/virtgpu_drm.h>

#include "../../mtlv/mtlv_proto.h"
#include "mtlcpp_runtime.h"
#include "mtlcpp_wire.h"

extern "C" int mtlcpp_dispatch_data_bytes(const void* obj, const uint8_t** out_ptr, size_t* out_len);

namespace {

constexpr size_t kHostPage = 16384;
// Reserved prefix in `batch` so the steady-state hot path (ndefs == 0) fills the 28-byte
// MTLV_OP_MSG_BATCH header in place and swaps buffers without copying up to 128 KiB per flush.
constexpr size_t kBatchHeaderSize = 28;
// Calls that return nothing collect in a batch. Past this size the batch goes to the host without
// waiting for it (pipelined up to kAsyncInFlight batches in flight), so the host runs them while
// the guest encodes the next.
const size_t kAsyncFlush = [] {
    const char* kb = getenv("MTLCPP_ASYNC_KB");  // tuning
    return (kb ? (size_t)atoi(kb) : 128) << 10;
}();

const size_t kAsyncInFlight = [] {
    const char* n = getenv("MTLCPP_ASYNC_INFLIGHT");  // tuning (1..32)
    int         v = n ? atoi(n) : 16;
    if (v < 1) v = 1;
    if (v > 32) v = 32;
    return (size_t)v;
}();

const size_t kStagingSlotBytes = [] {
    const char* mb = getenv("MTLCPP_STAGING_MB");  // tuning (default 32 MiB per slot, up to 4 slots)
    int         v = mb ? atoi(mb) : 32;
    if (v < 1) v = 1;
    if (v > 64) v = 64;
    return (size_t)v << 20;
}();

// What the transport needs to know about a selector or a receiver class, worked out once per name
// (names are interned, so the pointer identifies the string).
enum : uint32_t {
    S_RETAIN = 1u << 0, S_AUTORELEASE = 1u << 1, S_RELEASE = 1u << 2, S_RETAINCOUNT = 1u << 3,
    S_CONTENTS = 1u << 4, S_LENGTH = 1u << 5, S_DIDMODIFY = 1u << 6, S_NEWBUFFER = 1u << 7,
    S_NEWBUFFER_BYTES = 1u << 8, S_STATUS = 1u << 9, S_ERROR = 1u << 10, S_WAIT_COMPLETED = 1u << 11,
    S_WAIT = 1u << 12, S_ALLOC = 1u << 13, S_INIT = 1u << 14, S_OWNED = 1u << 15,
    S_SEND = 1u << 16,  // takes effect outside the batch (GPU work, CPU-side signals): send it now
    S_ADD_HANDLER = 1u << 17,  // a handler that only matters once the command buffer is committed
    S_NEWLIB_FILE = 1u << 18,  // newLibraryWithFile:error: rewritten to newLibraryWithData:error:
    S_GPU_ADDR = 1u << 19,     // gpuAddress: flush dirty host-backed buffer before returning GPU VA
    S_OBJC_SPECIAL = 1u << 20, // direct ObjC C-API helpers (dispatch_data, bytesNoCopy, counter respondsToSelector)
    C_POOL = 1u << 0, C_COMMAND_BUFFER = 1u << 1,
};
struct SelInfo {
    uint32_t               flags;
    uint32_t               name;  // wire id
    uint32_t               mem_args;  // bit i: argument i has a size rule (mtlcpp_mem_rules), looked up once
    bool                   texture_rule;  // one of them needs the receiver's pixel format
    const mtlcpp_mem_rule* mem_rules[MTLCPP_MAX_ARGS];
};

struct PairInfo {
    SelInfo     sel;
    uint32_t    cls;
    uint32_t    cls_name_id;  // wire id for receiver_class when is_class, else 0
    const char* ret_cls;      // pre-interned result class for '@' returns
};

struct Blob {
    uint32_t bo = 0, res = 0;
    void*    map = nullptr;
    size_t   size = 0;
    uint32_t bind_seq = 0;  // seq after which host has processed FN_BLOB_BUFFER for this blob
};

struct Transport {
    std::mutex           mu;
    int                  fd = -1;
    bool                 ready = false, failed = false;
    std::atomic<bool>    ready_fast{false};
    uint32_t             drop_name_id = 0;
    uint32_t             buf_write_id = 0, buf_read_id = 0, new_buf_len_id = 0;
    struct AsyncFence {
        uint32_t seq = 0;
        int      fd = -1;
    };

    static constexpr int kMaxStagingSlots = 4;

    mtlv_caps            caps{};
    Blob                 reply, status;
    Blob                 staging[kMaxStagingSlots];
    AsyncFence           staging_fence[kMaxStagingSlots];
    int                  staging_count = 0;
    int                  staging_next = 0;
    size_t               direct_shm_max = 4u << 20;  // <= 4 MiB use zero-copy SHM while under budget
    uint64_t             shm_soft_limit = 0;         // soft SHM ceiling; overflow spills to Tier-2 host buffers
    uint64_t             shm_bytes_live = 0;
    uint32_t             seq = 0;
    uint32_t             last_completed_seq = 0;
    uint64_t             next_blob_id = 1;
    std::vector<uint8_t> batch;       // queued messages (body only)
    std::vector<uint8_t> submit_rec;  // reusable record buffer for flush / flush_async
    uint32_t             queued = 0;
    std::deque<AsyncFence> async_fences;  // batches sent without waiting, in FIFO order

    // Names (selectors, classes, functions) go to the host once, as ids: new ones are defined in
    // the next batch, ahead of its messages.
    struct Named {
        uint32_t    id;
        std::string text;
    };
    std::unordered_map<const char*, Named>  names_by_ptr;
    std::unordered_map<std::string, uint32_t> names;
    std::vector<uint8_t>                    defs;
    uint32_t                                ndefs = 0, next_name = 1;

    // Each guest thread talks to the host on its own ring with its own reply blob, so one thread
    // waiting (in a blocking host call) holds up neither another thread's calls nor its reply.
    // Ring 0 carries the callback event waits; rings 1 .. kRings-1 are shared out to threads.
    static constexpr uint32_t kRings = 16;
    struct Channel {
        uint32_t ring = MTLV_RING_QUERY;
        Blob     reply;
    };
    uint32_t next_ring = 0;
    Channel* channel();

    bool     init();
    int      blob_create(size_t size, Blob* b);
    int      submit(std::vector<uint8_t>& rec, int* fence, uint32_t ring);
    int      query(std::vector<uint8_t>& rec, std::vector<uint8_t>* out, Channel* ch, std::unique_lock<std::mutex>* lk);
    void     batch_record(std::vector<uint8_t>& rec, uint32_t flags);
    int      flush(std::vector<uint8_t>* out, std::unique_lock<std::mutex>* lk = nullptr);
    int      flush_async(std::unique_lock<std::mutex>* lk = nullptr, AsyncFence* out_fence = nullptr);
    void     reap_async();
    int      wait_async_one(std::unique_lock<std::mutex>* lk = nullptr);
    int      wait_all_async(std::unique_lock<std::mutex>* lk = nullptr);
    uint32_t name_id(const char* s);

    std::unordered_map<const void*, Blob> buffer_blobs;  // Tier-1 direct SHM buffer proxy -> its blob

    // Tier-2 host-backed shared MTLBuffers: allocated on host Metal outside the 8/16 GiB PCI BAR.
    // GPU-only buffers (KV cache, activations) never allocate guest shadow RAM; CPU-touched buffers
    // lazily allocate an anonymous guest shadow and stream via `staging` on CPU <-> GPU transitions.
    struct HostBuffer {
        uint64_t length = 0;
        size_t   aligned_len = 0;
        void*    shadow = nullptr;
        bool     caller_owned = false;   // true for newBufferWithBytesNoCopy: never munmap shadow
        void*    deallocator = nullptr;  // _Block_copy of void (^)(void*, NS::UInteger)
    };
    struct PendingDealloc {
        void*    block;
        void*    ptr;
        uint64_t len;
    };
    std::unordered_map<const void*, HostBuffer> host_buffers;
    bool ensure_staging(int want_slots);
    int  wait_staging_slot(int slot);
    void reap_staging_fences();
    int  stage_write(uint64_t handle, const void* src, uint64_t dst_off, uint64_t len);
    int  stage_read(uint64_t handle, void* dst, uint64_t src_off, uint64_t len);
    int  flush_host_buffer(const void* obj, bool reclaim_shadow);

    // Answers the host marked constant (MTLCPP_RET_CONSTANT), by receiver proxy: a getter fixed
    // for the object's lifetime is asked once. Dropped when the proxy is freed.
    struct ConstAnswer {
        const char* sel;  // interned: compared by pointer
        bool        nil_object;
        uint16_t    size;
        uint8_t     data[MTLCPP_MAX_INLINE];
    };
    std::unordered_map<const void*, std::vector<ConstAnswer>> const_answers;
    void     blob_destroy(Blob& b);

    std::unordered_map<const char*, SelInfo>  sel_infos;
    std::unordered_map<const char*, uint32_t> class_flags;
    const SelInfo& sel_info(const char* sel);
    uint32_t       class_info(const char* cls);

    // Host-to-guest callbacks: the blocks the guest handed over, and the thread that runs them.
    struct Callback {
        void*                  block;  // copied with _Block_copy
        const mtlcpp_block*    info;
        std::vector<std::string> classes;
        const void*            receiver = nullptr;  // kept alive until the block's last call (below)
    };
    std::mutex                             cb_mu;
    std::unordered_map<uint64_t, Callback> callbacks;
    uint64_t                               next_callback = 1;
    bool                                   events_started = false;
    Blob                                   events;
    std::atomic<uint64_t>                  events_done{0};  // events run so far
    std::mutex                             done_mu;
    std::condition_variable                done_cv;
    std::thread::id                        events_thread;

    bool     sent_block = false;  // the message being encoded hands over a block
    uint64_t register_block(const void* block, const mtlcpp_block* info, const void* receiver);
    void     start_events();
    void     events_loop();
    void     wait_events(uint64_t posted);
};

Transport& T() {
    static Transport& t = *new Transport();
    return t;
}

int64_t getparam(int fd, uint64_t p) {
    int                    v = 0;
    drm_virtgpu_getparam gp{};
    gp.param = p;
    gp.value = (uintptr_t)&v;
    return ioctl(fd, DRM_IOCTL_VIRTGPU_GETPARAM, &gp) ? -errno : v;
}

int Transport::blob_create(size_t size, Blob* b) {
    *b = Blob{};
    b->size = (size ? size + kHostPage - 1 : kHostPage) / kHostPage * kHostPage;
    drm_virtgpu_resource_create_blob rc{};
    rc.blob_mem = VIRTGPU_BLOB_MEM_HOST3D;
    rc.blob_flags = VIRTGPU_BLOB_FLAG_USE_MAPPABLE;
    rc.size = b->size;
    rc.blob_id = next_blob_id++;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, &rc)) return -errno;
    b->bo = rc.bo_handle;
    b->res = rc.res_handle;
    drm_virtgpu_map m{};
    m.handle = b->bo;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_MAP, &m)) {
        int err = -errno;
        drm_gem_close gc{};
        gc.handle = b->bo;
        ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
        *b = Blob{};
        return err;
    }
    void* p = mmap(nullptr, b->size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)m.offset);
    if (p == MAP_FAILED) {
        int err = -errno;
        drm_gem_close gc{};
        gc.handle = b->bo;
        ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
        *b = Blob{};
        return err;
    }
    b->map = p;
    shm_bytes_live += b->size;
    return 0;
}

// Unmaps the blob and closes its handle; the host frees it once nothing uses it (the device keeps
// the memory while a host object still refers to it).
void Transport::blob_destroy(Blob& b) {
    if (b.map) munmap(b.map, b.size);
    if (b.bo) {
        if (shm_bytes_live >= b.size) shm_bytes_live -= b.size;
        else shm_bytes_live = 0;
        drm_gem_close gc{};
        gc.handle = b.bo;
        ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
    }
    b = Blob{};
}

inline void put_u32(std::vector<uint8_t>& v, uint32_t x) {
    const size_t n = v.size();
    v.resize(n + 4);
    memcpy(v.data() + n, &x, 4);
}

inline void put_bytes(std::vector<uint8_t>& v, const void* p, uint32_t len) {
    const size_t padded = ((size_t)len + 3u) & ~size_t(3);
    const size_t n = v.size();
    v.resize(n + 4 + padded);
    uint8_t* dst = v.data() + n;
    memcpy(dst, &len, 4);
    if (len) memcpy(dst + 4, p, len);
    if (padded > len) memset(dst + 4 + len, 0, padded - len);
}

inline void put_arg_bytes(std::vector<uint8_t>& v, uint32_t kind, const void* p, uint32_t len) {
    const size_t padded = ((size_t)len + 3u) & ~size_t(3);
    const size_t n = v.size();
    v.resize(n + 8 + padded);
    uint8_t* dst = v.data() + n;
    memcpy(dst, &kind, 4);
    memcpy(dst + 4, &len, 4);
    if (len) memcpy(dst + 8, p, len);
    if (padded > len) memset(dst + 8 + len, 0, padded - len);
}

inline void put_str(std::vector<uint8_t>& v, const char* s) { put_bytes(v, s ? s : "", s ? (uint32_t)strlen(s) : 0); }

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool parse_quota_token(const char* hex, uint8_t out[32]) {
    if (!hex) return false;
    for (int i = 0; i < 32; i++) {
        int hi = hex_nibble(hex[i * 2]);
        int lo = hi >= 0 ? hex_nibble(hex[i * 2 + 1]) : -1;
        if (hi < 0 || lo < 0) return false;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return hex[64] == '\0';
}

bool Transport::init() {
    if (ready || failed) return ready;
    failed = true;
    const char* node = getenv("MTLV_RENDER_NODE");
    fd = open(node ? node : "/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (fd < 0) return false;
    if (getparam(fd, VIRTGPU_PARAM_CONTEXT_INIT) != 1 || getparam(fd, VIRTGPU_PARAM_RESOURCE_BLOB) != 1) return false;
    drm_virtgpu_get_caps gc{};
    gc.cap_set_id = MTLV_CAPSET_ID;
    gc.cap_set_ver = MTLV_CAPSET_VERSION;
    gc.addr = (uintptr_t)&caps;
    gc.size = sizeof caps;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_GET_CAPS, &gc) || caps.magic != MTLV_MAGIC) return false;
    drm_virtgpu_context_set_param params[] = {
        {VIRTGPU_CONTEXT_PARAM_CAPSET_ID, MTLV_CAPSET_ID},
        {VIRTGPU_CONTEXT_PARAM_NUM_RINGS, kRings},
    };
    drm_virtgpu_context_init ci{};
    ci.num_params = 2;
    ci.ctx_set_params = (uintptr_t)params;
    if (ioctl(fd, DRM_IOCTL_VIRTGPU_CONTEXT_INIT, &ci)) return false;
    if (blob_create(MTLV_REPLY_SIZE, &reply) || blob_create(MTLV_STATUS_SLOTS * MTLV_STATUS_SLOT_SIZE, &status)) return false;
    std::vector<uint8_t> rec;
    put_u32(rec, MTLV_OP_SETUP);
    put_u32(rec, 20);
    put_u32(rec, 0);
    put_u32(rec, reply.res);
    put_u32(rec, status.res);
    failed = false;
    ready = true;
    if (query(rec, nullptr, nullptr, nullptr) != 0) {
        ready = false;
        failed = true;
        return false;
    }
    if (const char* tok_hex = getenv("METAL_VIRTIO_QUOTA_TOKEN"); tok_hex && tok_hex[0]) {
        uint8_t tok[32];
        if (!parse_quota_token(tok_hex, tok)) {
            ready = false;
            failed = true;
            return false;
        }
        std::vector<uint8_t> arec;
        put_u32(arec, MTLV_OP_QUOTA_ATTACH);
        put_u32(arec, 44);
        put_u32(arec, 0);
        arec.insert(arec.end(), tok, tok + sizeof tok);
        std::vector<uint8_t> out;
        if (query(arec, &out, nullptr, nullptr) != 0) {
            ready = false;
            failed = true;
            return false;
        }
        if (out.size() >= 16) {
            uint64_t granted_mem = 0, granted_ap = 0;
            memcpy(&granted_mem, out.data(), 8);
            memcpy(&granted_ap, out.data() + 8, 8);
            if (granted_mem > 0 && granted_mem < caps.recommended_max_working_set_size) {
                caps.recommended_max_working_set_size = granted_mem;
            }
            if (granted_ap > 0 && granted_ap < caps.shm_size) {
                caps.shm_size = granted_ap;
            }
        }
    }
    // Configure Tier-1 direct SHM limits (default: <= 4 MiB per buffer and <= 50% of SHM window).
    if (const char* env_max = getenv("MTLCPP_DIRECT_SHM_MAX_MB")) {
        long mb = strtol(env_max, nullptr, 10);
        direct_shm_max = mb > 0 ? ((size_t)mb << 20) : 0;
    }
    const uint64_t hard_cap = (caps.shm_size * 3) / 4;
    shm_soft_limit = caps.shm_size / 2;
    if (const char* env_budget = getenv("MTLCPP_SHM_BUDGET_MB")) {
        long mb = strtol(env_budget, nullptr, 10);
        uint64_t req = mb > 0 ? ((uint64_t)mb << 20) : 0;
        shm_soft_limit = req < hard_cap ? req : hard_cap;
    }
    batch.reserve(kBatchHeaderSize + kAsyncFlush + (64u << 10));
    batch.resize(kBatchHeaderSize);
    submit_rec.reserve(kBatchHeaderSize + kAsyncFlush + (64u << 10));
    ready_fast.store(true, std::memory_order_release);
    return ready;
}

uint32_t Transport::name_id(const char* s) {
    if (!s || !*s) return 0;
    auto it = names_by_ptr.find(s);
    if (it != names_by_ptr.end() && it->second.text == s) return it->second.id;
    uint32_t id;
    auto     jt = names.find(s);
    if (jt != names.end()) {
        id = jt->second;
    } else {
        id = next_name++;
        names.emplace(s, id);
        put_u32(defs, id);
        put_str(defs, s);
        ndefs++;
    }
    names_by_ptr[s] = Named{id, s};
    return id;
}

bool is(const char* a, const char* b);
bool returns_owned(const char* sel);

const SelInfo& Transport::sel_info(const char* sel) {
    auto it = sel_infos.find(sel);
    if (it != sel_infos.end()) return it->second;
    static const struct {
        const char* name;
        uint32_t    flag;
    } kSel[] = {
        {"retain", S_RETAIN}, {"autorelease", S_AUTORELEASE}, {"release", S_RELEASE}, {"retainCount", S_RETAINCOUNT},
        {"contents", S_CONTENTS}, {"length", S_LENGTH}, {"didModifyRange:", S_DIDMODIFY},
        {"newBufferWithLength:options:", S_NEWBUFFER}, {"newBufferWithBytes:length:options:", S_NEWBUFFER | S_NEWBUFFER_BYTES},
        {"status", S_STATUS}, {"error", S_ERROR}, {"waitUntilCompleted", S_WAIT_COMPLETED | S_WAIT},
        {"waitUntilScheduled", S_WAIT}, {"alloc", S_ALLOC}, {"init", S_INIT},
        {"commit", S_SEND}, {"setSignaledValue:", S_SEND},
        {"addCompletedHandler:", S_ADD_HANDLER}, {"addScheduledHandler:", S_ADD_HANDLER},
        {"newLibraryWithFile:error:", S_NEWLIB_FILE}, {"gpuAddress", S_GPU_ADDR},
        {"newLibraryWithData:error:", S_OBJC_SPECIAL},
        {"newBufferWithBytesNoCopy:length:options:deallocator:", S_OBJC_SPECIAL},
        {"respondsToSelector:", S_OBJC_SPECIAL},
        {"setSupportIndirectCommandBuffers:", S_OBJC_SPECIAL},
    };
    SelInfo info{};
    info.name = name_id(sel);
    for (const auto& k : kSel)
        if (is(sel, k.name)) info.flags |= k.flag;
    for (unsigned i = 0; i < MTLCPP_MAX_ARGS; i++)
        if (const mtlcpp_mem_rule* r = mtlcpp_mem_rule_for(sel, i)) {
            info.mem_args |= 1u << i;
            info.mem_rules[i] = r;
            if (r->rule == MTLCPP_LEN_TEXTURE) info.texture_rule = true;
        }
    if (returns_owned(sel)) info.flags |= S_OWNED;
    return sel_infos.emplace(sel, info).first->second;
}

uint32_t Transport::class_info(const char* cls) {
    if (!cls) return 0;
    auto it = class_flags.find(cls);
    if (it != class_flags.end()) return it->second;
    uint32_t f = 0;
    if (is(cls, "NSAutoreleasePool") || is(cls, "NS::AutoreleasePool")) f |= C_POOL;
    if (is(cls, "MTL::CommandBuffer") || is(cls, "MTLCommandBuffer")) f |= C_COMMAND_BUFFER;
    return class_flags.emplace(cls, f).first->second;
}

// The calling thread's channel: a ring of its own (shared once threads outnumber the rings) and a
// reply blob, made on first use and freed when the thread ends. Call with the lock held.
struct ChannelOwner {
    Transport::Channel* ch = nullptr;
    ~ChannelOwner();
};
thread_local ChannelOwner t_channel;

Transport::Channel* Transport::channel() {
    if (t_channel.ch) return t_channel.ch;
    auto* ch = new Channel();
    ch->ring = 1 + next_ring++ % (kRings - 1);
    if (blob_create(MTLV_REPLY_SIZE, &ch->reply)) ch->reply = Blob{};  // falls back to the shared one
    t_channel.ch = ch;
    return ch;
}

ChannelOwner::~ChannelOwner() {
    if (!ch) return;
    std::lock_guard<std::mutex> g(T().mu);
    if (ch->reply.bo) T().blob_destroy(ch->reply);
    delete ch;
    ch = nullptr;
}

// Sends one query on `ring`; *fence gets the fence fd that signals when the host has answered it.
int Transport::submit(std::vector<uint8_t>& rec, int* fence, uint32_t ring) {
    uint32_t s = ++seq;
    const uint32_t rec_len = (uint32_t)rec.size();
    memcpy(&rec[4], &rec_len, 4);
    memcpy(&rec[8], &s, 4);
    drm_virtgpu_execbuffer eb{};
    eb.flags = VIRTGPU_EXECBUF_FENCE_FD_OUT | VIRTGPU_EXECBUF_RING_IDX;
    eb.size = (uint32_t)rec.size();
    eb.command = (uintptr_t)rec.data();
    eb.fence_fd = -1;
    eb.ring_idx = ring;
    while (ioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &eb))
        if (errno != EINTR && errno != EAGAIN) return -errno;
    *fence = eb.fence_fd;
    return 0;
}

int wait_fence(int fence) {
    pollfd p{fence, POLLIN, 0};
    while (poll(&p, 1, -1) < 0)
        if (errno != EINTR) return -errno;
    close(fence);
    return 0;
}

void Transport::reap_async() {
    while (!async_fences.empty()) {
        pollfd p{async_fences.front().fd, POLLIN, 0};
        if (poll(&p, 1, 0) <= 0) break;
        close(async_fences.front().fd);
        async_fences.pop_front();
    }
}

int Transport::wait_async_one(std::unique_lock<std::mutex>* lk) {
    if (async_fences.empty()) return 0;
    const int f = async_fences.front().fd;
    async_fences.pop_front();
    if (lk) lk->unlock();
    int e = wait_fence(f);
    if (lk) lk->lock();
    return e;
}

int Transport::wait_all_async(std::unique_lock<std::mutex>* lk) {
    int err = 0;
    while (!async_fences.empty()) {
        int e = wait_async_one(lk);
        if (e && !err) err = e;
    }
    return err;
}

// Sends a query and waits for its answer. A message batch goes on `ch`'s ring and is answered in
// `ch`'s reply blob; other queries use the context's own. With `lk`, the transport lock is let go
// while waiting, so other threads can encode and send meanwhile.
int Transport::query(std::vector<uint8_t>& rec, std::vector<uint8_t>* out, Channel* ch, std::unique_lock<std::mutex>* lk) {
    const double t0 = mtlcpp_stats_on ? mtlcpp_now_us() : 0;
    struct Account {
        double t0;
        ~Account() {
            if (!mtlcpp_stats_on) return;
            mtlcpp_stats.round_trips++;
            mtlcpp_stats.query_us += mtlcpp_now_us() - t0;
        }
    } account{t0};
    uint32_t op = 0;
    memcpy(&op, rec.data(), 4);
    const bool  is_batch = op == MTLV_OP_MSG_BATCH;
    const Blob& rb = is_batch && ch && ch->reply.map ? ch->reply : reply;
    const uint32_t ring = is_batch && ch ? ch->ring : MTLV_RING_QUERY;
    if (is_batch) memcpy(&rec[12], &rb.res, 4);  // where the host writes the answer
    int fence = -1;
    if (int e = submit(rec, &fence, ring)) return e;
    const uint32_t s = seq;
    if (lk) lk->unlock();
    int waited = wait_fence(fence);
    if (lk) lk->lock();
    if (waited) return waited;
    if ((int32_t)(s - last_completed_seq) > 0) last_completed_seq = s;
    // The host runs batches FIFO per context, so any async batch submitted before `s` is done.
    while (!async_fences.empty() && (int32_t)(s - async_fences.front().seq) > 0) {
        close(async_fences.front().fd);
        async_fences.pop_front();
    }
    for (int i = 0; i < kMaxStagingSlots; i++) {
        if (staging_fence[i].fd >= 0 && (int32_t)(s - staging_fence[i].seq) > 0) {
            close(staging_fence[i].fd);
            staging_fence[i] = AsyncFence{};
        }
    }
    const mtlv_reply* h = (const mtlv_reply*)rb.map;
    if (h->seq != s) return -1;
    uint32_t len = h->len < MTLV_REPLY_SIZE - sizeof(mtlv_reply) ? h->len : 0;
    const uint8_t* d = (const uint8_t*)rb.map + sizeof(mtlv_reply);
    if (h->err) {
        fprintf(stderr, "mtlcpp: host: %.*s\n", (int)len, (const char*)d);
        return h->err;
    }
    if (out) out->assign(d, d + len);
    return 0;
}

void Transport::batch_record(std::vector<uint8_t>& rec, uint32_t flags) {
    if (ndefs == 0 && batch.size() >= kBatchHeaderSize) {
        const uint32_t op = MTLV_OP_MSG_BATCH;
        const uint32_t zero = 0;
        memcpy(batch.data() + 0, &op, 4);
        memcpy(batch.data() + 4, &zero, 4);   // length, set by submit
        memcpy(batch.data() + 8, &zero, 4);   // seq, set by submit
        memcpy(batch.data() + 12, &zero, 4);  // reply blob resource, set by query/flush_async
        memcpy(batch.data() + 16, &flags, 4);
        memcpy(batch.data() + 20, &zero, 4);  // ndefs == 0
        memcpy(batch.data() + 24, &queued, 4);
        rec.swap(batch);
        batch.resize(kBatchHeaderSize);
        queued = 0;
        return;
    }
    const size_t body_len = batch.size() > kBatchHeaderSize ? batch.size() - kBatchHeaderSize : 0;
    rec.clear();
    rec.reserve(kBatchHeaderSize + defs.size() + body_len);
    put_u32(rec, MTLV_OP_MSG_BATCH);
    put_u32(rec, 0);  // length, set by submit
    put_u32(rec, 0);  // seq, set by submit
    put_u32(rec, 0);  // reply blob resource, set by query (0: the context's)
    put_u32(rec, flags);
    put_u32(rec, ndefs);
    rec.insert(rec.end(), defs.begin(), defs.end());
    put_u32(rec, queued);
    if (body_len) rec.insert(rec.end(), batch.begin() + kBatchHeaderSize, batch.end());
    defs.clear();
    ndefs = 0;
    batch.resize(kBatchHeaderSize);
    queued = 0;
}

int Transport::flush(std::vector<uint8_t>* out, std::unique_lock<std::mutex>* lk) {
    if (!queued) return 0;
    batch_record(submit_rec, 0);
    // submit() runs before lk is unlocked inside query(), so submit_rec is copied into the kernel
    // while locked and `batch` is already reset for any concurrent encoder thread.
    return query(submit_rec, out, channel(), lk);
}

// Sends the batch without waiting for its answer, pipelining up to kAsyncInFlight batches in
// flight. A failure is reported by the host in the answer to the next batch that is waited for.
int Transport::flush_async(std::unique_lock<std::mutex>* lk, AsyncFence* out_fence) {
    if (!queued) return 0;
    if (async_fences.size() >= (kAsyncInFlight + 1) / 2) reap_async();
    if (async_fences.size() >= kAsyncInFlight) {
        const double t0 = mtlcpp_stats_on ? mtlcpp_now_us() : 0;
        int          e = wait_async_one(lk);
        if (mtlcpp_stats_on) mtlcpp_stats.query_us += mtlcpp_now_us() - t0;
        if (e) return e;
        if (!queued) return 0;  // flushed by another thread while unlocked
    }
    batch_record(submit_rec, MTLCPP_BATCH_ASYNC);
    Channel* ch = channel();
    const uint32_t res = ch->reply.map ? ch->reply.res : reply.res;
    memcpy(&submit_rec[12], &res, 4);
    int fence = -1;
    if (int e = submit(submit_rec, &fence, ch->ring)) return e;
    if (out_fence) {
        *out_fence = AsyncFence{seq, fence};
    } else if (fence >= 0) {
        async_fences.push_back(AsyncFence{seq, fence});
    }
    return 0;
}

// ---- host-to-guest callbacks --------------------------------------------------------------------

thread_local std::vector<Transport::PendingDealloc> t_pending_deallocs;

void run_pending_deallocators() {
    while (!t_pending_deallocs.empty()) {
        auto batch = std::move(t_pending_deallocs);
        t_pending_deallocs.clear();
        for (const auto& d : batch) {
            struct DeallocBlock {
                void* isa;
                int   flags, reserved;
                void (*invoke)(void*, void*, size_t);
            };
            ((DeallocBlock*)d.block)->invoke(d.block, d.ptr, (size_t)d.len);
            _Block_release(d.block);
        }
    }
}

void release_object(const void* obj);

// The receiver (the command buffer a completion handler is added to, say) is kept until the block's
// last call, as Metal keeps it: the handler gets that same object. Without this, a program that
// let go of the command buffer before it completed had the guest drop its handle, and the handler
// got a handle the host no longer knew (MLX does this: its handlers' status() calls failed).
uint64_t Transport::register_block(const void* block, const mtlcpp_block* info, const void* receiver) {
    Callback cb{_Block_copy(block), info, {}, receiver};
    if (receiver) mtlcpp_proxy_ref(receiver, +1);
    for (const char* p = info->classes; *p;) {
        const char* q = strchr(p, ',');
        cb.classes.emplace_back(p, q ? (size_t)(q - p) : strlen(p));
        if (!q) break;
        p = q + 1;
    }
    uint64_t cbid;
    {
        std::lock_guard<std::mutex> g(cb_mu);
        cbid = next_callback++;
        callbacks.emplace(cbid, std::move(cb));
    }
    start_events();
    return cbid;
}

void Transport::start_events() {
    if (events_started) return;
    if (blob_create(64u << 10, &events)) {
        fprintf(stderr, "mtlcpp: no events blob; callbacks will not run\n");
        return;
    }
    events_started = true;
    std::thread([this] { events_loop(); }).detach();
}

// Waits on ring 0 for events, runs each one's block with its arguments, and counts it done.
void Transport::events_loop() {
    events_thread = std::this_thread::get_id();
    uint32_t ev_seq = 0;
    for (;;) {
        std::vector<uint8_t> rec;
        put_u32(rec, MTLV_OP_MSG_EVENTS);
        put_u32(rec, 16);
        put_u32(rec, ++ev_seq);
        put_u32(rec, events.res);
        drm_virtgpu_execbuffer eb{};
        eb.flags = VIRTGPU_EXECBUF_FENCE_FD_OUT | VIRTGPU_EXECBUF_RING_IDX;
        eb.size = (uint32_t)rec.size();
        eb.command = (uintptr_t)rec.data();
        eb.fence_fd = -1;
        eb.ring_idx = MTLV_RING_CMD;
        while (ioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, &eb))
            if (errno != EINTR && errno != EAGAIN) {
                fprintf(stderr, "mtlcpp: events wait failed: %s\n", strerror(errno));
                return;
            }
        if (wait_fence(eb.fence_fd)) return;
        const uint8_t* m = (const uint8_t*)events.map;
        uint32_t       seq, count, bytes;
        memcpy(&seq, m, 4);
        memcpy(&count, m + 4, 4);
        memcpy(&bytes, m + 8, 4);
        if (seq != ev_seq || bytes > events.size - 16) {
            fprintf(stderr, "mtlcpp: events wait rejected by the host\n");
            return;
        }
        const uint8_t* p = m + 16;
        const uint8_t* end = p + bytes;
        for (uint32_t e = 0; e < count && p + 16 <= end; e++) {
            uint64_t cbid;
            uint32_t flags, n;
            memcpy(&cbid, p, 8);
            memcpy(&flags, p + 8, 4);
            memcpy(&n, p + 12, 4);
            p += 16;
            uint64_t    words[4] = {0, 0, 0, 0};
            const void* made[4] = {nullptr, nullptr, nullptr, nullptr};  // proxies made for this call
            Callback    cb{};
            {
                std::lock_guard<std::mutex> g(cb_mu);
                auto it = callbacks.find(cbid);
                if (it != callbacks.end()) cb = it->second;
            }
            for (uint32_t i = 0; i < n && p + 16 <= end; i++, p += 16) {
                uint32_t kind;
                uint64_t v;
                memcpy(&kind, p, 4);
                memcpy(&v, p + 8, 8);
                if (i >= 4) continue;
                if (kind == MTLCPP_ARG_OBJECT && v) {
                    id obj = mtlcpp_proxy_lookup(v);
                    if (!obj && !(v >> 63) && getenv("MTLCPP_DEBUG_EVENTS"))
                        fprintf(stderr, "mtlcpp: event %llu argument %u: guest handle %llu has no proxy\n", (unsigned long long)cbid, i,
                                (unsigned long long)v);
                    if (!obj) {  // a +0 object for the call: released after it, so the host drops it
                        const char* cls = i < cb.classes.size() && !cb.classes[i].empty() ? cb.classes[i].c_str() : "NS::Object";
                        obj = mtlcpp_proxy(v, cls);
                        made[i] = obj;
                    }
                    words[i] = (uint64_t)obj;
                } else {
                    words[i] = v;
                }
            }
            if ((flags & MTLCPP_EVENT_COMPLETED) && words[0]) {
                std::lock_guard<std::mutex> g(mu);
                mtlcpp_proxy_set_aux((const void*)words[0], 4 /* Completed */);
            }
            if (cb.block) {
                struct Layout {
                    void* isa;
                    int   flags, reserved;
                    void (*invoke)(void*, uint64_t, uint64_t, uint64_t, uint64_t);
                };
                ((Layout*)cb.block)->invoke(cb.block, words[0], words[1], words[2], words[3]);
            }
            {
                std::lock_guard<std::mutex> g(mu);
                for (const void* o : made)
                    if (o) release_object(o);
            }
            run_pending_deallocators();
            if (flags & MTLCPP_EVENT_FINAL) {
                void*       finished = nullptr;
                const void* receiver = nullptr;
                {
                    std::lock_guard<std::mutex> g(cb_mu);
                    auto it = callbacks.find(cbid);
                    if (it != callbacks.end()) {
                        finished = it->second.block;
                        receiver = it->second.receiver;
                        callbacks.erase(it);
                    }
                }
                // Not under cb_mu: freeing the block frees what it captured, and that can call into
                // Metal (MLX's handlers hold its buffers), which takes the transport lock. A thread
                // that holds the transport lock takes cb_mu to add a handler: the two deadlocked.
                if (finished) _Block_release(finished);
                if (receiver) {
                    {
                        std::lock_guard<std::mutex> g(mu);
                        release_object(receiver);
                    }
                    run_pending_deallocators();
                }
            }
            {
                std::lock_guard<std::mutex> g(done_mu);
                events_done++;
            }
            done_cv.notify_all();
        }
    }
}

// Returns once the events the host had posted (as of a reply) have run, so a completed handler has
// run by the time waitUntilCompleted returns, as natively. Not on the events thread itself.
void Transport::wait_events(uint64_t posted) {
    if (!events_started || std::this_thread::get_id() == events_thread) return;
    std::unique_lock<std::mutex> g(done_mu);
    done_cv.wait(g, [&] { return events_done >= posted; });
}

// ---- encoding one message -----------------------------------------------------------------------

struct OutParam {
    int      index;
    uint64_t handle;
    void**   where;
};

// A byte output the host returns (getBytes): where it goes and how big the guest expects it. One over
// what a reply carries comes back in a blob of its own instead (MTLCPP_ARG_OUTBLOB).
struct OutBytes {
    int      index;
    void*    where;
    uint64_t size;
    Blob     blob;
};
thread_local std::vector<OutBytes> t_out_bytes;  // for the message being encoded

// MTLCPP_STATS=2: the calls that waited for the host, by receiver class and selector (under mu).
std::unordered_map<std::string, uint64_t>& sync_counts() {
    static auto& m = *new std::unordered_map<std::string, uint64_t>();
    return m;
}

void drop_out_blobs() {
    for (OutBytes& o : t_out_bytes)
        if (o.blob.res) T().blob_destroy(o.blob);
}

// The size of pointer argument i by the shared rule (mtlcpp_wire.h), from this call's values.
uint64_t mem_size(const mtlcpp_call* c, const mtlcpp_mem_rule* rule) {
    const uint8_t* vals[MTLCPP_MAX_ARGS];
    uint32_t       lens[MTLCPP_MAX_ARGS];
    for (int j = 0; j < c->nargs; j++) {
        const char k = c->args[j].kind[0];
        vals[j] = c->args[j].data;
        lens[j] = strchr("^*@:?[", k) ? 0 : c->args[j].size;  // values only
    }
    int64_t px = rule->rule == MTLCPP_LEN_TEXTURE ? mtlcpp_proxy_aux(c->receiver_obj) : 0;
    return mtlcpp_mem_bytes(rule, vals, lens, (unsigned)c->nargs, px > 0 ? mtlcpp_format_block((uint64_t)px) : 0);
}

// The generated description of a block argument (mtlcpp_blocks): the receiver's own class first,
// then any class with that selector and argument if they all agree.
const mtlcpp_block* block_info(const mtlcpp_call* c, int arg) {
    const mtlcpp_block* any = nullptr;
    for (const mtlcpp_block& b : mtlcpp_blocks) {
        if (b.arg != arg || strcmp(b.selector, c->selector)) continue;
        if (c->receiver_class && !strcmp(b.cls, c->receiver_class)) return &b;
        if (any && strcmp(any->kinds, b.kinds)) return nullptr;
        any = &b;
    }
    return any;
}

bool encode(const mtlcpp_call* c, uint32_t flags, uint32_t sel_id, uint32_t cls_id, std::vector<OutParam>* outs,
            const SelInfo* si = nullptr) {
    std::vector<uint8_t>& b = T().batch;
    const size_t          start = b.size();
    const char*           sel = c ? c->selector : "";
    const uint64_t        recv = c ? c->receiver : 0;
    const uint64_t        reth = c ? c->ret_handle : 0;
    const uint32_t        nargs = c ? (uint32_t)c->nargs : 0;
    b.resize(start + 32);
    uint8_t* hdr = b.data() + start;
    memcpy(hdr + 0, &flags, 4);
    memcpy(hdr + 4, &recv, 8);
    memcpy(hdr + 12, &reth, 8);
    memcpy(hdr + 20, &sel_id, 4);
    memcpy(hdr + 24, &cls_id, 4);
    memcpy(hdr + 28, &nargs, 4);
    for (int i = 0; c && i < c->nargs; i++) {
        const mtlcpp_val& v = c->args[i];
        const char        k = v.kind[0];
        if (k == '@') {
            put_arg_bytes(b, MTLCPP_ARG_OBJECT, v.data, 8);
        } else if (k == 'D') {  // blob data (newLibraryWithFile: rewritten): u32 res, u64 size
            put_arg_bytes(b, MTLCPP_ARG_BLOBDATA, v.data, 12);
        } else if (k == ':') {
            const char* s = (const char*)v.ptr;
            put_arg_bytes(b, MTLCPP_ARG_SELECTOR, s ? s : "", s ? (uint32_t)strlen(s) : 0);
        } else if (k == '*') {
            if (!v.ptr) {
                put_arg_bytes(b, MTLCPP_ARG_NULL, nullptr, 0);
            } else {
                put_arg_bytes(b, MTLCPP_ARG_CSTRING, v.ptr, (uint32_t)strlen((const char*)v.ptr) + 1);
            }
        } else if (k == '^' && v.kind[1] == '@' && !v.kind[2]) {
            if (!v.ptr) {
                put_arg_bytes(b, MTLCPP_ARG_NULL, nullptr, 0);
            } else {
                uint64_t h = mtlcpp_new_handle();
                put_arg_bytes(b, MTLCPP_ARG_OUTOBJ, &h, 8);
                outs->push_back({i, h, (void**)v.ptr});
            }
        } else if (const mtlcpp_mem_rule* rule =
                       ((k == '^' || k == '[') && v.ptr)
                           ? (si ? si->mem_rules[i] : mtlcpp_mem_rule_for(sel, (unsigned)i))
                           : nullptr) {
            const uint64_t n = mem_size(c, rule);
            if (mtlcpp_mem_objects(rule)) {  // an array of objects: their handles
                std::vector<uint64_t> hs(n / 8);
                for (size_t j = 0; j < hs.size(); j++) hs[j] = mtlcpp_handle(((const void* const*)v.ptr)[j]);
                put_arg_bytes(b, MTLCPP_ARG_OBJECTS, hs.data(), (uint32_t)(hs.size() * 8));
                continue;
            }
            if (!n) {
                fprintf(stderr, "mtlcpp: -[%s %s] argument %d: size not computable (format or region not supported)\n",
                        c->receiver_class, c->selector, i);
                b.resize(start);
                return false;
            }
            if (rule->out && n > MTLCPP_OUT_INLINE_MAX) {  // too big for a reply: into a blob of its own
                Blob ob;
                if (T().blob_create(n, &ob)) {
                    fprintf(stderr, "mtlcpp: -[%s %s] argument %d: no blob for %llu bytes out\n", c->receiver_class, c->selector,
                            i, (unsigned long long)n);
                    b.resize(start);
                    return false;
                }
                uint8_t d[12];
                memcpy(d, &ob.res, 4);
                memcpy(d + 4, &n, 8);
                put_arg_bytes(b, MTLCPP_ARG_OUTBLOB, d, 12);
                t_out_bytes.push_back({i, (void*)v.ptr, n, ob});
            } else if (rule->out) {  // the host writes it and sends the bytes back
                put_arg_bytes(b, MTLCPP_ARG_OUTBYTES, nullptr, 0);
                t_out_bytes.push_back({i, (void*)v.ptr, n, Blob{}});
            } else {
                put_arg_bytes(b, MTLCPP_ARG_CSTRING, v.ptr, (uint32_t)n);
            }
        } else if (k == '?' && v.ptr) {
            const mtlcpp_block* info = block_info(c, i);
            if (!info) {
                fprintf(stderr, "mtlcpp: -[%s %s] argument %d: this block cannot be called back from the host\n",
                        c->receiver_class, c->selector, i);
                b.resize(start);
                return false;
            }
            uint64_t cbid = T().register_block(v.ptr, info, c->is_class ? nullptr : c->receiver_obj);
            put_arg_bytes(b, MTLCPP_ARG_BLOCK, &cbid, 8);
            T().sent_block = true;
        } else if (k == '^' || k == '?' || k == '[') {
            if (v.ptr) {
                fprintf(stderr, "mtlcpp: -[%s %s] argument %d (%s) needs per-selector marshaling, not supported yet\n",
                        c->receiver_class, c->selector, i, v.kind);
                b.resize(start);
                return false;
            }
            put_arg_bytes(b, MTLCPP_ARG_NULL, nullptr, 0);
        } else {
            put_arg_bytes(b, MTLCPP_ARG_VALUE, v.data, v.size);
        }
    }
    T().queued++;
    return true;
}

bool is(const char* a, const char* b) { return !strcmp(a, b); }


// Shared buffers are blobs: mapped into the guest, wrapped on the host by the MTLBuffer it already
// keeps for every blob. Private buffers have no CPU mapping and are created on the host.
// The text of an NS::String proxy (its handle in `data`), from the host.
bool library_path(const uint8_t* data, std::string* out) {
    uint64_t h = 0;
    memcpy(&h, data, 8);
    if (!h) return false;
    mtlcpp_call u{};
    u.selector = "UTF8String";
    u.receiver = h;
    std::vector<OutParam> none;
    encode(&u, 0, T().name_id("UTF8String"), 0, &none);
    std::vector<uint8_t> reply;
    if (T().flush(&reply) || reply.size() < 8) return false;
    uint32_t kind, n;
    memcpy(&kind, &reply[0], 4);
    memcpy(&n, &reply[4], 4);
    if (kind != MTLCPP_RET_CSTRING || 8 + (size_t)n > reply.size()) return false;
    out->assign((const char*)&reply[8], strnlen((const char*)&reply[8], n));
    return true;
}

int new_blob_buffer(const mtlcpp_call* c, uint64_t length, const void* bytes, mtlcpp_val* ret) {
    Transport& t = T();
    Blob       blob;
    if (t.blob_create(length, &blob)) return -1;
    if (bytes) memcpy(blob.map, bytes, length);
    mtlcpp_call fn{};
    fn.ret_handle = c->ret_handle;
    fn.nargs = 1;
    fn.args[0].kind = "I";
    fn.args[0].size = 4;
    memcpy(fn.args[0].data, &blob.res, 4);
    std::vector<OutParam> none;
    // Not waited for: the guest picked the handle, and the host fails this only if the blob is
    // gone, which it cannot be (it is reported with the next answer then, as for any batch).
    encode(&fn, MTLCPP_MSG_FUNCTION, t.name_id(MTLCPP_FN_BLOB_BUFFER), 0, &none);
    static const char* kBufferClass = mtlcpp_intern("MTL::Buffer");
    id buf = mtlcpp_proxy_interned(c->ret_handle, kBufferClass);
    mtlcpp_proxy_set_memory(buf, blob.map, length);
    blob.bind_seq = t.seq + 1;
    t.buffer_blobs[buf] = blob;
    // What the host would answer, known here: a buffer over guest memory is in no heap, and on
    // Apple silicon Metal sub-allocates buffers <= 16 KiB (reporting allocatedSize == length) and
    // rounds larger buffers up to host pages.
    static const char* kHeap = sel_getName(sel_registerName("heap"));  // the interned name, as calls carry
    static const char* kAllocated = sel_getName(sel_registerName("allocatedSize"));
    Transport::ConstAnswer heap{kHeap, true, 0, {}}, allocated{kAllocated, false, 8, {}};
    const uint64_t         size = length <= kHostPage ? length : (uint64_t)blob.size;
    memcpy(allocated.data, &size, 8);
    t.const_answers[buf] = {heap, allocated};
    ret->ptr = buf;
    if (t.batch.size() > kAsyncFlush) return t.flush_async();
    return 0;
}

bool Transport::ensure_staging(int want_slots) {
    if (want_slots > kMaxStagingSlots) want_slots = kMaxStagingSlots;
    auto alloc_one = [&](Blob* dst) -> bool {
        size_t want = kStagingSlotBytes;
        // Keep the entire 4-slot staging ring within 12.5% of the PCI BAR aperture.
        if (caps.shm_size > 0 && caps.shm_size / (size_t)(kMaxStagingSlots * 8) < want) {
            want = (size_t)(caps.shm_size / (size_t)(kMaxStagingSlots * 8));
        }
        if (want < kHostPage) want = kHostPage;
        want = (want + kHostPage - 1) / kHostPage * kHostPage;
        if (blob_create(want, dst) == 0) return true;
        if (want > (16u << 20) && blob_create(16u << 20, dst) == 0) return true;
        if (want > (4u << 20) && blob_create(4u << 20, dst) == 0) return true;
        if (want > (1u << 20) && blob_create(1u << 20, dst) == 0) return true;
        if (want > (64u << 10) && blob_create(64u << 10, dst) == 0) return true;
        return false;
    };
    while (staging_count < want_slots) {
        if (!alloc_one(&staging[staging_count])) break;
        staging_count++;
    }
    return staging_count > 0;
}

void Transport::reap_staging_fences() {
    for (int i = 0; i < staging_count; i++) {
        if (staging_fence[i].fd < 0) continue;
        pollfd p{staging_fence[i].fd, POLLIN, 0};
        if (poll(&p, 1, 0) > 0) {
            close(staging_fence[i].fd);
            staging_fence[i] = AsyncFence{};
        }
    }
}

int Transport::wait_staging_slot(int slot) {
    if (staging_fence[slot].fd < 0) return 0;
    int f = staging_fence[slot].fd;
    staging_fence[slot] = AsyncFence{};
    return wait_fence(f);
}

int Transport::stage_write(uint64_t handle, const void* src, uint64_t dst_off, uint64_t len) {
    if (!len) return 0;
    if (!ensure_staging(kMaxStagingSlots)) return -1;
    if (!buf_write_id) buf_write_id = name_id(MTLCPP_FN_BUF_WRITE);
    reap_staging_fences();
    const uint8_t* p = (const uint8_t*)src;
    for (uint64_t off = 0; off < len;) {
        const int   slot = staging_next % staging_count;
        staging_next = (slot + 1) % staging_count;
        if (wait_staging_slot(slot) != 0) return -1;
        const Blob&    sb = staging[slot];
        const uint64_t chunk = std::min<uint64_t>(len - off, (uint64_t)sb.size);
        memcpy(sb.map, p + off, (size_t)chunk);
        const uint64_t host_off = dst_off + off;
        const size_t   start = batch.size();
        const uint32_t flags = MTLCPP_MSG_FUNCTION, zero32 = 0, nargs = 3;
        const uint64_t zero64 = 0;
        batch.resize(start + 32);
        uint8_t* hdr = batch.data() + start;
        memcpy(hdr + 0, &flags, 4);
        memcpy(hdr + 4, &handle, 8);
        memcpy(hdr + 12, &zero64, 8);
        memcpy(hdr + 20, &buf_write_id, 4);
        memcpy(hdr + 24, &zero32, 4);
        memcpy(hdr + 28, &nargs, 4);
        put_arg_bytes(batch, MTLCPP_ARG_VALUE, &sb.res, 4);
        put_arg_bytes(batch, MTLCPP_ARG_VALUE, &host_off, 8);
        put_arg_bytes(batch, MTLCPP_ARG_VALUE, &chunk, 8);
        queued++;
        AsyncFence af{};
        if (flush_async(nullptr, &af) != 0) return -1;
        staging_fence[slot] = af;
        off += chunk;
    }
    return 0;
}

int Transport::stage_read(uint64_t handle, void* dst, uint64_t src_off, uint64_t len) {
    if (!len) return 0;
    if (!ensure_staging(1)) return -1;
    if (!buf_read_id) buf_read_id = name_id(MTLCPP_FN_BUF_READ);
    if (wait_staging_slot(0) != 0) return -1;
    const Blob& sb = staging[0];
    uint8_t*    p = (uint8_t*)dst;
    for (uint64_t off = 0; off < len;) {
        const uint64_t chunk = std::min<uint64_t>(len - off, (uint64_t)sb.size);
        const uint64_t host_off = src_off + off;
        const size_t   start = batch.size();
        const uint32_t flags = MTLCPP_MSG_FUNCTION, zero32 = 0, nargs = 3;
        const uint64_t zero64 = 0;
        batch.resize(start + 32);
        uint8_t* hdr = batch.data() + start;
        memcpy(hdr + 0, &flags, 4);
        memcpy(hdr + 4, &handle, 8);
        memcpy(hdr + 12, &zero64, 8);
        memcpy(hdr + 20, &buf_read_id, 4);
        memcpy(hdr + 24, &zero32, 4);
        memcpy(hdr + 28, &nargs, 4);
        put_arg_bytes(batch, MTLCPP_ARG_VALUE, &sb.res, 4);
        put_arg_bytes(batch, MTLCPP_ARG_VALUE, &host_off, 8);
        put_arg_bytes(batch, MTLCPP_ARG_VALUE, &chunk, 8);
        queued++;
        if (flush(nullptr, nullptr) != 0) return -1;
        memcpy(p + off, sb.map, (size_t)chunk);
        off += chunk;
    }
    return 0;
}

int Transport::flush_host_buffer(const void* obj, bool reclaim_shadow) {
    auto it = host_buffers.find(obj);
    if (it == host_buffers.end()) return 0;
    HostBuffer& hb = it->second;
    if (hb.shadow && (mtlcpp_proxy_flags(obj) & MTLCPP_PROXY_CPU_DIRTY)) {
        if (stage_write(mtlcpp_handle(obj), hb.shadow, 0, hb.length) != 0) return -1;
    }
    if (reclaim_shadow && hb.shadow && !hb.caller_owned) {
        munmap(hb.shadow, hb.aligned_len);
        hb.shadow = nullptr;
    }
    mtlcpp_proxy_set_flags(obj, MTLCPP_PROXY_HOST_BUF | MTLCPP_PROXY_GPU_USED);
    return 0;
}

// Tier-2 host-backed shared MTLBuffer: allocated directly in host Metal memory outside the
// virtio-gpu PCI BAR. Consumes 0 bytes of PCI BAR and 0 bytes of guest RAM unless contents() is called.
int new_host_buffer(const mtlcpp_call* c, uint64_t length, uint64_t options, const void* bytes, mtlcpp_val* ret,
                    bool caller_owned = false, const void* deallocator = nullptr) {
    Transport& t = T();
    if (!t.new_buf_len_id) t.new_buf_len_id = t.name_id("newBufferWithLength:options:");
    const size_t   start = t.batch.size();
    const uint32_t flags = 0, zero32 = 0, nargs = 2;
    t.batch.resize(start + 32);
    uint8_t* hdr = t.batch.data() + start;
    memcpy(hdr + 0, &flags, 4);
    memcpy(hdr + 4, &c->receiver, 8);
    memcpy(hdr + 12, &c->ret_handle, 8);
    memcpy(hdr + 20, &t.new_buf_len_id, 4);
    memcpy(hdr + 24, &zero32, 4);
    memcpy(hdr + 28, &nargs, 4);
    put_arg_bytes(t.batch, MTLCPP_ARG_VALUE, &length, 8);
    put_arg_bytes(t.batch, MTLCPP_ARG_VALUE, &options, 8);
    t.queued++;

    static const char* kBufferClass = mtlcpp_intern("MTL::Buffer");
    const size_t       aligned = (length ? length + kHostPage - 1 : kHostPage) / kHostPage * kHostPage;
    id                 buf = mtlcpp_proxy_interned(c->ret_handle, kBufferClass);
    mtlcpp_proxy_set_length(buf, length);
    const uint32_t init_flags = caller_owned
                                    ? (MTLCPP_PROXY_HOST_BUF | MTLCPP_PROXY_CPU_DIRTY)
                                    : (MTLCPP_PROXY_HOST_BUF | (bytes ? MTLCPP_PROXY_GPU_USED : 0));
    mtlcpp_proxy_set_flags(buf, init_flags);
    t.host_buffers[buf] = Transport::HostBuffer{
        length, aligned, caller_owned ? const_cast<void*>(bytes) : nullptr, caller_owned,
        (caller_owned && deallocator) ? _Block_copy(deallocator) : nullptr};

    static const char* kHeap = sel_getName(sel_registerName("heap"));
    static const char* kAllocated = sel_getName(sel_registerName("allocatedSize"));
    static const char* kStorageMode = sel_getName(sel_registerName("storageMode"));
    Transport::ConstAnswer heap{kHeap, true, 0, {}};
    Transport::ConstAnswer allocated{kAllocated, false, 8, {}};
    Transport::ConstAnswer smode{kStorageMode, false, 8, {}};
    const uint64_t         alloc_sz = (!caller_owned && length <= kHostPage) ? length : (uint64_t)aligned;
    const uint64_t         storage = (options >> 4) & 0xF;
    memcpy(allocated.data, &alloc_sz, 8);
    memcpy(smode.data, &storage, 8);
    t.const_answers[buf] = {heap, allocated, smode};

    if (!caller_owned && bytes && length > 0) {
        if (t.stage_write(c->ret_handle, bytes, 0, length) != 0) {
            release_object(buf);
            return -1;
        }
    }
    ret->ptr = buf;
    if (t.batch.size() > kAsyncFlush) return t.flush_async();
    return 0;
}

int sync_host_buf_args(Transport& t, const mtlcpp_call* c, uint32_t sf, const SelInfo& si) {
    if ((sf & S_GPU_ADDR) && c->receiver_obj) {
        const uint32_t rf = mtlcpp_proxy_flags(c->receiver_obj);
        if ((rf & MTLCPP_PROXY_HOST_BUF) && (rf & MTLCPP_PROXY_CPU_DIRTY)) {
            if (t.flush_host_buffer(c->receiver_obj, false) != 0) return -1;
        }
    }
    for (int i = 0; i < c->nargs; i++) {
        const mtlcpp_val& v = c->args[i];
        const char        k = v.kind[0];
        if (k == '@' && v.ptr) {
            const uint32_t af = mtlcpp_proxy_flags(v.ptr);
            if (af & MTLCPP_PROXY_HOST_BUF) {
                if (af & MTLCPP_PROXY_CPU_DIRTY) {
                    if (t.flush_host_buffer(v.ptr, false) != 0) return -1;
                } else if (!(af & MTLCPP_PROXY_GPU_USED)) {
                    mtlcpp_proxy_set_flags(v.ptr, af | MTLCPP_PROXY_GPU_USED);
                }
            }
        } else if ((k == '^' || k == '[') && !(k == '^' && v.kind[1] == '@' && !v.kind[2]) &&
                   v.ptr && si.mem_rules[i] && mtlcpp_mem_objects(si.mem_rules[i])) {
            const uint64_t count = mem_size(c, si.mem_rules[i]) / 8;
            const void* const* objs = (const void* const*)v.ptr;
            for (uint64_t j = 0; j < count; j++) {
                if (!objs[j]) continue;
                const uint32_t af = mtlcpp_proxy_flags(objs[j]);
                if (af & MTLCPP_PROXY_HOST_BUF) {
                    if (af & MTLCPP_PROXY_CPU_DIRTY) {
                        if (t.flush_host_buffer(objs[j], false) != 0) return -1;
                    } else if (!(af & MTLCPP_PROXY_GPU_USED)) {
                        mtlcpp_proxy_set_flags(objs[j], af | MTLCPP_PROXY_GPU_USED);
                    }
                }
            }
        }
    }
    return 0;
}

// The caller owns (+1) what these return; anything else comes back autoreleased (+0).
bool returns_owned(const char* sel) {
    for (const char* family : {"alloc", "new", "copy", "mutableCopy", "init"}) {
        size_t n = strlen(family);
        if (!strncmp(sel, family, n) && !(sel[n] >= 'a' && sel[n] <= 'z')) return true;
    }
    return false;
}

// Autorelease pools live in the guest, per thread, as in Objective-C: objects returned +0 (and
// those sent autorelease) are released when the innermost pool around them drains, so the host
// drops them unless the program retained them. Without a pool they stay, as they would natively.
struct Pool {
    const void*              pool;
    std::vector<const void*> objects;
};
thread_local std::vector<Pool> t_pools;

void release_object(const void* obj);

void autorelease(const void* obj) {
    if (obj && !t_pools.empty()) t_pools.back().objects.push_back(obj);
}

void drain(const void* pool) {
    size_t i = t_pools.size();
    while (i > 0 && t_pools[i - 1].pool != pool) i--;
    if (i == 0) return;  // not a live pool
    while (t_pools.size() >= i) {
        std::vector<const void*> objs = std::move(t_pools.back().objects);
        t_pools.pop_back();
        for (auto it = objs.rbegin(); it != objs.rend(); ++it) release_object(*it);
    }
}

// Handles NSAutoreleasePool messages; returns false for anything else.
bool pool_message(const mtlcpp_call* c, mtlcpp_val* ret) {
    const char* sel = c->selector;
    if (c->is_class) {
        if (is(sel, "alloc")) ret->ptr = mtlcpp_proxy(0, "NS::AutoreleasePool");
        else if (is(sel, "addObject:")) autorelease(c->args[0].ptr);
        return true;
    }
    if (is(sel, "init")) {
        t_pools.push_back(Pool{c->receiver_obj, {}});
        ret->ptr = c->receiver_obj;
    } else if (is(sel, "drain") || is(sel, "release")) {
        drain(c->receiver_obj);
        mtlcpp_proxy_free(c->receiver_obj);  // drain releases the pool too
    } else if (is(sel, "addObject:")) {
        autorelease(c->args[0].ptr);
    } else if (is(sel, "retain") || is(sel, "autorelease")) {
        ret->ptr = c->receiver_obj;
    }
    return true;
}

static int virtio_backend_locked(Transport& t, std::unique_lock<std::mutex>& g, const mtlcpp_call* c, mtlcpp_val* ret);

// A library from a file in the guest: the guest reads the file and the host gets its bytes as
// newLibraryWithData:, so it never opens a path a guest names.
static int handle_new_library_with_file(Transport& t, std::unique_lock<std::mutex>& g, const mtlcpp_call* c, mtlcpp_val* ret) {
    struct BlobGuard {
        Blob blob;
        ~BlobGuard() {
            if (blob.bo) T().blob_destroy(blob);
        }
    } lib_blob;
    std::string path;
    if (!library_path(c->args[0].data, &path)) return -1;
    std::vector<uint8_t> bytes;
    if (FILE* f = fopen(path.c_str(), "rb")) {
        uint8_t chunk[1 << 16];
        for (size_t n; (n = fread(chunk, 1, sizeof chunk, f)) > 0;) bytes.insert(bytes.end(), chunk, chunk + n);
        fclose(f);
    }
    if (bytes.empty()) bytes.push_back(0);  // not a library: the host's Metal reports the error
    if (t.blob_create(bytes.size(), &lib_blob.blob)) return -1;
    memcpy(lib_blob.blob.map, bytes.data(), bytes.size());
    mtlcpp_call lib_call = *c;
    lib_call.selector = "newLibraryWithData:error:";
    lib_call.backend_slot = nullptr;
    lib_call.args[0].kind = "D";
    const uint64_t size = bytes.size();
    memcpy(lib_call.args[0].data, &lib_blob.blob.res, 4);
    memcpy(lib_call.args[0].data + 4, &size, 8);
    return virtio_backend_locked(t, g, &lib_call, ret);
}

static int virtio_backend_locked(Transport& t, std::unique_lock<std::mutex>& g, const mtlcpp_call* c, mtlcpp_val* ret) {
    const char* sel = c->selector;
    const char  rk = c->sig ? c->sig->ret[0] : 'v';
    // Selector and class facts, cached in the runtime's per-(class, selector) slot when there is one.
    const PairInfo* pi = c->backend_slot ? (const PairInfo*)*c->backend_slot : nullptr;
    PairInfo        local;
    if (!pi) {
        local = PairInfo{t.sel_info(sel), t.class_info(c->receiver_class),
                         c->is_class ? t.name_id(c->receiver_class) : 0,
                         rk == '@' ? mtlcpp_intern(mtlcpp_result_class(c)) : nullptr};
        pi = &local;
        if (c->backend_slot) *c->backend_slot = new PairInfo(local);  // lives for the process
    }
    const SelInfo& si = pi->sel;
    const uint32_t sf = si.flags;
    const uint32_t cf = pi->cls;

    if (sf & S_OBJC_SPECIAL) {
        if (!strcmp(sel, "newLibraryWithData:error:") && c->nargs >= 1 && c->args[0].kind[0] == '^' && c->args[0].ptr) {
            const uint8_t* ptr = nullptr;
            size_t         sz = 0;
            if (mtlcpp_dispatch_data_bytes(c->args[0].ptr, &ptr, &sz)) {
                struct BlobGuard {
                    Blob blob;
                    ~BlobGuard() {
                        if (blob.bo) T().blob_destroy(blob);
                    }
                } lib_blob;
                const size_t blen = sz > 0 ? sz : 1;
                if (t.blob_create(blen, &lib_blob.blob)) return -1;
                if (sz > 0) memcpy(lib_blob.blob.map, ptr, sz);
                else ((uint8_t*)lib_blob.blob.map)[0] = 0;
                mtlcpp_call lib_call = *c;
                lib_call.backend_slot = nullptr;
                lib_call.args[0].kind = "D";
                const uint64_t size64 = blen;
                memcpy(lib_call.args[0].data, &lib_blob.blob.res, 4);
                memcpy(lib_call.args[0].data + 4, &size64, 8);
                return virtio_backend_locked(t, g, &lib_call, ret);
            }
        } else if (!strcmp(sel, "newBufferWithBytesNoCopy:length:options:deallocator:") && c->nargs >= 4) {
            const void* ptr = c->args[0].ptr;
            uint64_t    length = 0, options = 0;
            memcpy(&length, c->args[1].data, 8);
            memcpy(&options, c->args[2].data, 8);
            if (!ptr || !length) {
                ret->ptr = nullptr;
                return 0;
            }
            return new_host_buffer(c, length, options, ptr, ret, /*caller_owned=*/true, c->args[3].ptr);
        } else if (!strcmp(sel, "respondsToSelector:") && c->nargs >= 1 && c->args[0].kind[0] == ':' &&
                   c->args[0].ptr) {
            const char* qsel = (const char*)c->args[0].ptr;
            if (!strcmp(qsel, "counterSets") ||
                !strcmp(qsel, "newCounterSampleBufferWithDescriptor:error:") ||
                !strcmp(qsel, "supportsCounterSampling:")) {
                memset(ret->data, 0, 8);
                return 0;
            }
        } else if (!strcmp(sel, "setSupportIndirectCommandBuffers:") && c->nargs >= 1) {
            if (!c->args[0].data[0]) return 0;  // false is the Metal default; avoid host allowlist refusal
        }
    }
    if ((sf & S_NEWLIB_FILE) && c->receiver_class && !c->is_class && c->nargs == 2) {
        return handle_new_library_with_file(t, g, c, ret);
    }

    // A getter the host said is fixed for this object's lifetime: answer from the guest.
    if (!c->is_class && c->nargs == 0 && rk != 'v' && !t.const_answers.empty()) {
        auto it = t.const_answers.find(c->receiver_obj);
        if (it != t.const_answers.end())
            for (const Transport::ConstAnswer& a : it->second)
                if (a.sel == sel) {
                    if (a.nil_object) ret->ptr = nullptr;
                    else memcpy(ret->data, a.data, a.size), ret->size = a.size;
                    return 0;
                }
    }

    // C functions from MTLDevice.hpp arrive with an empty receiver class.
    if (c->receiver_class && !c->receiver_class[0]) {
        std::vector<OutParam> none;
        encode(c, MTLCPP_MSG_FUNCTION, t.name_id(sel), 0, &none);
        std::vector<uint8_t> out;
        if (t.flush(&out) || out.size() < 12) return -1;
        memcpy(ret->data, &out[8], 4);  // present
        return 0;
    }

    // Autorelease pools are kept in the guest (the host also drains its own pool after every batch).
    if ((cf & C_POOL) && pool_message(c, ret)) return 0;

    // Lifetime is counted in the guest; the host hears only about the last release.
    if (sf & (S_RETAIN | S_AUTORELEASE)) {
        if (sf & S_RETAIN) mtlcpp_proxy_ref(c->receiver_obj, +1);
        else autorelease(c->receiver_obj);
        ret->ptr = c->receiver_obj;
        return 0;
    }
    if (sf & S_RELEASE) {
        release_object(c->receiver_obj);
        return 0;
    }
    if (sf & S_RETAINCOUNT) {
        uint64_t n = (uint64_t)mtlcpp_proxy_ref(c->receiver_obj, 0);
        memcpy(ret->data, &n, 8);
        return 0;
    }

    // Shared buffers (Tier-1 direct SHM and Tier-2 host-backed with lazy CPU shadow).
    if (sf & (S_CONTENTS | S_LENGTH | S_DIDMODIFY)) {
        uint64_t len = 0;
        void*    mem = mtlcpp_proxy_memory(c->receiver_obj, &len);
        if (mem) {
            if (sf & S_CONTENTS) ret->ptr = mem;
            else if (sf & S_LENGTH) memcpy(ret->data, &len, 8);
            return 0;  // didModifyRange: is a no-op for coherent direct SHM
        }
        const uint32_t pf = mtlcpp_proxy_flags(c->receiver_obj);
        if (pf & MTLCPP_PROXY_HOST_BUF) {
            if (sf & S_LENGTH) {
                uint64_t hlen = mtlcpp_proxy_length(c->receiver_obj);
                memcpy(ret->data, &hlen, 8);
                return 0;
            }
            auto it = t.host_buffers.find(c->receiver_obj);
            if (it != t.host_buffers.end()) {
                Transport::HostBuffer& hb = it->second;
                if (sf & S_CONTENTS) {
                    if (!hb.shadow) {
                        void* p = mmap(nullptr, hb.aligned_len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
                        if (p == MAP_FAILED) return -1;
                        hb.shadow = p;
                    }
                    if ((pf & MTLCPP_PROXY_GPU_USED) && !(pf & MTLCPP_PROXY_CPU_DIRTY)) {
                        if (t.stage_read(c->receiver, hb.shadow, 0, hb.length) != 0) return -1;
                    }
                    mtlcpp_proxy_set_flags(c->receiver_obj, (pf & ~MTLCPP_PROXY_GPU_USED) | MTLCPP_PROXY_CPU_DIRTY);
                    ret->ptr = hb.shadow;
                    return 0;
                }
                if (sf & S_DIDMODIFY) {
                    uint64_t loc = 0, rlen = hb.length;
                    if (c->nargs >= 1 && c->args[0].size >= 16) {
                        memcpy(&loc, c->args[0].data, 8);
                        memcpy(&rlen, c->args[0].data + 8, 8);
                    }
                    if (loc > hb.length) loc = hb.length;
                    if (rlen > hb.length - loc) rlen = hb.length - loc;
                    if (hb.shadow && (pf & MTLCPP_PROXY_CPU_DIRTY)) {
                        if (rlen > 0 && t.stage_write(c->receiver, (const uint8_t*)hb.shadow + loc, loc, rlen) != 0) return -1;
                        if (loc == 0 && rlen >= hb.length) {
                            if (!hb.caller_owned) {
                                munmap(hb.shadow, hb.aligned_len);
                                hb.shadow = nullptr;
                            }
                            mtlcpp_proxy_set_flags(c->receiver_obj, MTLCPP_PROXY_HOST_BUF | MTLCPP_PROXY_GPU_USED);
                        }
                    }
                    return 0;
                }
            }
        }
    }
    if (sf & S_NEWBUFFER) {
        const bool with_bytes = sf & S_NEWBUFFER_BYTES;
        uint64_t   length = 0, options = 0;
        memcpy(&length, c->args[with_bytes ? 1 : 0].data, 8);
        memcpy(&options, c->args[with_bytes ? 2 : 1].data, 8);
        const uint64_t storage = (options >> 4) & 0xF;  // MTLResourceStorageModeShift
        if (storage != 2 /* private */) {
            const size_t aligned = (length ? length + kHostPage - 1 : kHostPage) / kHostPage * kHostPage;
            const bool   prefer_shm = (aligned <= t.direct_shm_max) &&
                                      (t.shm_bytes_live + aligned <= t.shm_soft_limit);
            if (prefer_shm && new_blob_buffer(c, length, with_bytes ? c->args[0].ptr : nullptr, ret) == 0) {
                return 0;
            }
            return new_host_buffer(c, length, options, with_bytes ? c->args[0].ptr : nullptr, ret);
        }
        if (with_bytes) {
            fprintf(stderr, "mtlcpp: newBufferWithBytes into a private buffer is not supported yet\n");
            return -1;
        }
    }

    const uint32_t flags = c->is_class ? MTLCPP_MSG_CLASS : 0;
    std::vector<OutParam> outs;
    if (c->sig && c->sig->transport == MTLCPP_UNSUPPORTED) {
        fprintf(stderr, "mtlcpp: -[%s %s] has no meaning without a display; not supported\n", c->receiver_class, sel);
        return -1;
    }
    // A command buffer's final status needs no round trip once it is known.
    if ((cf & C_COMMAND_BUFFER) && c->nargs == 0 && (sf & (S_STATUS | S_ERROR))) {
        const int64_t st = mtlcpp_proxy_aux(c->receiver_obj);
        if (st == 4 /* Completed */) {
            if (sf & S_STATUS) memcpy(ret->data, &st, 8);
            else memset(ret->data, 0, 8);  // nil: a completed command buffer has no error
            return 0;
        }
    }

    // A texture's pixel format sizes its replaceRegion/getBytes data: ask once, before encoding.
    if (!t_out_bytes.empty()) {
        drop_out_blobs();  // from a call that failed before its reply
        t_out_bytes.clear();
    }
    if (si.texture_rule) {
        for (int i = 0; i < c->nargs; i++) {
            const mtlcpp_mem_rule* rule = c->args[i].ptr ? si.mem_rules[i] : nullptr;
            if (!rule || rule->rule != MTLCPP_LEN_TEXTURE || mtlcpp_proxy_aux(c->receiver_obj) >= 0) continue;
            mtlcpp_call pf{};
            pf.selector = "pixelFormat";
            pf.receiver = c->receiver;
            std::vector<OutParam> none;
            encode(&pf, 0, t.name_id("pixelFormat"), 0, &none);
            std::vector<uint8_t> out;
            if (t.flush(&out) || out.size() < 16) return -1;
            uint64_t f = 0;
            memcpy(&f, &out[8], 8);
            mtlcpp_proxy_set_aux(c->receiver_obj, (int64_t)f);
        }
    }

    if (sync_host_buf_args(t, c, sf, si) != 0) return -1;

    if (!encode(c, flags, si.name, pi->cls_name_id, &outs, &si)) return -1;

    if (outs.empty() && c->sig && rk == '@' &&
        (c->sig->transport == MTLCPP_PIPELINED || (c->is_class ? (sf & S_ALLOC) : (sf & S_INIT)))) {
        // Pipelined (the generator's hot list, alloc and init): the guest already picked the result's
        // handle, and these return nil only when the host is out of memory. If one does return nil,
        // the host treats its handle as nil from then on (messages to it do nothing), as Objective-C
        // does for messages to nil; the guest's pointer is not null, the one visible difference.
        ret->ptr = pi->ret_cls ? mtlcpp_proxy_interned(c->ret_handle, pi->ret_cls) : mtlcpp_result_proxy(c);
        if (!(sf & S_OWNED)) autorelease(ret->ptr);
        if (t.batch.size() > kAsyncFlush) return t.flush_async();
        return 0;
    }

    // waitUntilCompleted brings the final status back with it: the batch ends with a status query.
    const bool wait_status = (cf & C_COMMAND_BUFFER) && (sf & S_WAIT_COMPLETED);
    if (wait_status) {
        mtlcpp_call st{};
        st.receiver = c->receiver;
        st.receiver_class = c->receiver_class;
        std::vector<OutParam> none;
        st.selector = "status";
        encode(&st, 0, t.name_id("status"), 0, &none);
    }

    const bool needs_reply = rk != 'v' || !outs.empty() || !t_out_bytes.empty() || (sf & S_WAIT);
    if (!needs_reply) {
        // Natively these start something right away (GPU work, a compile whose handler the program
        // waits for, a CPU-side signal), so the batch goes now, without waiting for an answer.
        const bool send_now = (sf & S_SEND) || (t.sent_block && !(sf & S_ADD_HANDLER));
        t.sent_block = false;
        if (send_now || t.batch.size() > kAsyncFlush) return t.flush_async(&g);
        return 0;
    }
    t.sent_block = false;
    if (mtlcpp_stats_on > 1) sync_counts()[std::string(c->receiver_class ? c->receiver_class : "?") + " " + sel]++;
    std::vector<uint8_t> out;
    if (t.flush(&out, &g)) return -1;  // the lock is let go while the host works on it
    if (out.size() < 8) return -1;
    uint32_t kind, n;
    memcpy(&kind, &out[0], 4);
    memcpy(&n, &out[4], 4);
    const bool constant = (kind & MTLCPP_RET_CONSTANT) && !c->is_class && c->nargs == 0 && c->receiver_obj;
    kind &= 0xff;
    size_t pos = 8;
    if (pos + ((n + 3) & ~3u) > out.size()) return -1;
    const uint8_t* bytes = &out[pos];
    pos += (n + 3) & ~3u;
    if (constant && ((kind == MTLCPP_RET_OBJECT && n >= 4) || (kind == MTLCPP_RET_VALUE && n <= MTLCPP_MAX_INLINE))) {
        Transport::ConstAnswer a{sel, kind == MTLCPP_RET_OBJECT, (uint16_t)(kind == MTLCPP_RET_VALUE ? n : 0), {}};
        if (kind == MTLCPP_RET_VALUE) memcpy(a.data, bytes, n);
        t.const_answers[c->receiver_obj].push_back(a);
    }
    if (wait_status) {
        int64_t st = -1;
        if (kind == MTLCPP_RET_VALUE && n == 8) memcpy(&st, bytes, 8);
        if (st == 4 || st == 5) mtlcpp_proxy_set_aux(c->receiver_obj, st);
        uint64_t posted = 0;  // after nout and nbytes (both 0 for status): events posted by now
        if (pos + 16 <= out.size()) memcpy(&posted, &out[pos + 8], 8);
        g.unlock();  // the handlers may call into Metal themselves
        t.wait_events(posted);
        return 0;
    }
    if (kind == MTLCPP_RET_OBJECT && n >= 4) {
        uint32_t present = 0;
        memcpy(&present, bytes, 4);
        if (present && rk == '@') {
            ret->ptr = pi->ret_cls ? mtlcpp_proxy_interned(c->ret_handle, pi->ret_cls) : mtlcpp_result_proxy(c);
            if (!(sf & S_OWNED)) autorelease(ret->ptr);
        }
    } else if (kind == MTLCPP_RET_CSTRING) {
        ret->ptr = strndup((const char*)bytes, n);  // owned by the guest; strings stay valid
    } else if (kind == MTLCPP_RET_VALUE) {
        memcpy(ret->data, bytes, n < MTLCPP_MAX_INLINE ? n : MTLCPP_MAX_INLINE);
        ret->size = (uint16_t)n;
    }
    uint32_t nout = 0;
    if (pos + 4 <= out.size()) memcpy(&nout, &out[pos], 4), pos += 4;
    for (uint32_t i = 0; i < nout && pos + 8 <= out.size(); i++, pos += 8) {
        uint32_t idx, present;
        memcpy(&idx, &out[pos], 4);
        memcpy(&present, &out[pos + 4], 4);
        for (const OutParam& o : outs)
            if ((uint32_t)o.index == idx) {
                *o.where = present ? (void*)mtlcpp_proxy(o.handle, "NS::Error") : nullptr;
                autorelease(*o.where);  // out-parameters come back autoreleased
            }
    }
    uint32_t nbytes = 0;  // byte outputs (getBytes): exactly the size both sides computed
    if (pos + 4 <= out.size()) memcpy(&nbytes, &out[pos], 4), pos += 4;
    for (uint32_t i = 0; i < nbytes && pos + 8 <= out.size(); i++) {
        uint32_t idx, len;
        memcpy(&idx, &out[pos], 4);
        memcpy(&len, &out[pos + 4], 4);
        pos += 8;
        if (pos + len > out.size()) return -1;
        for (const OutBytes& o : t_out_bytes)
            if ((uint32_t)o.index == idx && len == o.size && !o.blob.res) memcpy(o.where, &out[pos], len);
        pos += (len + 3) & ~3u;
    }
    for (const OutBytes& o : t_out_bytes)  // the host wrote these into their blobs before replying
        if (o.blob.res) memcpy(o.where, o.blob.map, o.size);
    if (!t_out_bytes.empty()) drop_out_blobs();
    return 0;
}

}  // namespace

extern "C" int mtlcpp_virtio_backend(const mtlcpp_call* c, mtlcpp_val* ret, void*) {
    Transport& t = T();
    // Lock-free fast path for cached local-only calls (retain/autorelease/non-final release and
    // shared-buffer contents/length/didModifyRange:) once transport init has completed.
    if (t.ready_fast.load(std::memory_order_acquire) && c->backend_slot) {
        if (const auto* pi = (const PairInfo*)*c->backend_slot) {
            const uint32_t sf = pi->sel.flags;
            if (!c->is_class && !(pi->cls & C_POOL)) {
                if (sf & S_RETAIN) {
                    mtlcpp_proxy_ref(c->receiver_obj, +1);
                    ret->ptr = c->receiver_obj;
                    return 0;
                }
                if (sf & S_AUTORELEASE) {
                    autorelease(c->receiver_obj);
                    ret->ptr = c->receiver_obj;
                    return 0;
                }
                if (sf & S_RELEASE) {
                    if (mtlcpp_proxy_release_nonfinal(c->receiver_obj)) return 0;
                } else if (sf & S_RETAINCOUNT) {
                    uint64_t n = (uint64_t)mtlcpp_proxy_ref(c->receiver_obj, 0);
                    memcpy(ret->data, &n, 8);
                    return 0;
                } else if (sf & (S_CONTENTS | S_LENGTH | S_DIDMODIFY)) {
                    uint64_t len = 0;
                    void*    mem = mtlcpp_proxy_memory(c->receiver_obj, &len);
                    if (mem) {
                        if (sf & S_CONTENTS) ret->ptr = mem;
                        else if (sf & S_LENGTH) memcpy(ret->data, &len, 8);
                        return 0;
                    }
                    if ((sf & S_LENGTH) && (mtlcpp_proxy_flags(c->receiver_obj) & MTLCPP_PROXY_HOST_BUF)) {
                        uint64_t hlen = mtlcpp_proxy_length(c->receiver_obj);
                        memcpy(ret->data, &hlen, 8);
                        return 0;
                    }
                }
            }
        }
    }
    std::unique_lock<std::mutex> g(t.mu);
    if (!t.ready && !t.init()) {
        fprintf(stderr, "mtlcpp: no Metal virtio-gpu device (capset %u)\n", MTLV_CAPSET_ID);
        return -1;
    }
    int rc = virtio_backend_locked(t, g, c, ret);
    if (g.owns_lock()) g.unlock();
    run_pending_deallocators();
    return rc;
}

namespace {
void release_object(const void* obj) {
    if (mtlcpp_proxy_ref(obj, -1) != 0) return;
    const uint64_t h = mtlcpp_handle(obj);
    const uint32_t pf = mtlcpp_proxy_flags(obj);
    auto           blob = T().buffer_blobs.find(obj);
    if (pf & MTLCPP_PROXY_HOST_BUF) {
        auto hit = T().host_buffers.find(obj);
        if (hit != T().host_buffers.end()) {
            if (hit->second.deallocator) {
                t_pending_deallocs.push_back(
                    Transport::PendingDealloc{hit->second.deallocator, hit->second.shadow, hit->second.length});
            }
            if (hit->second.shadow && !hit->second.caller_owned) {
                munmap(hit->second.shadow, hit->second.aligned_len);
            }
            T().host_buffers.erase(hit);
        }
    }
    if (!T().const_answers.empty()) T().const_answers.erase(obj);  // a new proxy may reuse the address
    mtlcpp_proxy_free(obj);
    if (h) {
        Transport& t = T();
        if (!t.drop_name_id) t.drop_name_id = t.name_id(MTLCPP_FN_DROP);
        std::vector<uint8_t>& b = t.batch;
        const size_t          start = b.size();
        const uint32_t        flags = MTLCPP_MSG_FUNCTION, zero32 = 0;
        const uint64_t        zero64 = 0;
        b.resize(start + 32);
        uint8_t* hdr = b.data() + start;
        memcpy(hdr + 0, &flags, 4);
        memcpy(hdr + 4, &h, 8);
        memcpy(hdr + 12, &zero64, 8);
        memcpy(hdr + 20, &t.drop_name_id, 4);
        memcpy(hdr + 24, &zero32, 4);
        memcpy(hdr + 28, &zero32, 4);
        t.queued++;
    }
    if (blob != T().buffer_blobs.end()) {  // a shared buffer: its blob goes too
        Blob b = blob->second;
        T().buffer_blobs.erase(blob);
        // If FN_BLOB_BUFFER for this blob has not yet completed on the host, flush before closing
        // the GEM handle so RESOURCE_UNREF does not race ahead of the queued bind message.
        if (b.bind_seq && (int32_t)(b.bind_seq - T().last_completed_seq) > 0) {
            T().flush(nullptr);
        }
        T().blob_destroy(b);
    }
}
}  // namespace

__attribute__((destructor)) static void mtlcpp_flush_at_exit() {
    Transport& t = T();
    std::lock_guard<std::mutex> g(t.mu);
    if (t.ready) {
        if (t.queued) {  // on the context's own channel: thread channels are gone by now
            std::vector<uint8_t> rec;
            t.batch_record(rec, 0);
            t.query(rec, nullptr, nullptr, nullptr);
        }
        t.wait_all_async();
        for (int i = 0; i < Transport::kMaxStagingSlots; i++) t.wait_staging_slot(i);
    }
    if (mtlcpp_stats_on) {
        const mtlcpp_stats_t& s = mtlcpp_stats;
        const double          guest = s.dispatch_us - s.query_us;
        fprintf(stderr, "mtlcpp stats: %llu messages, %llu round trips; guest %.3f us/message, host and transport %.1f us/round trip\n",
                (unsigned long long)s.messages, (unsigned long long)s.round_trips, s.messages ? guest / s.messages : 0.0,
                s.round_trips ? s.query_us / s.round_trips : 0.0);
        if (mtlcpp_stats_on > 1) {
            std::vector<std::pair<uint64_t, std::string>> v;
            for (auto& [k, n] : sync_counts()) v.push_back({n, k});
            std::sort(v.rbegin(), v.rend());
            for (size_t i = 0; i < v.size() && i < 15; i++) fprintf(stderr, "  %8llu waited  %s\n", (unsigned long long)v[i].first, v[i].second.c_str());
        }
    }
}
