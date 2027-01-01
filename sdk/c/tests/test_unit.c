/*
 * test_unit.c - Offline unit tests for libmetal_virtio (no /dev/dri/renderD128 required)
 *
 * Covers:
 *   1. Alignment rounding & overflow protection
 *   2. Range bounds checking (overflow-safe)
 *   3. Tier-2 staging slot sizing & chunk planning math
 *   4. Quota token hex parser & mtlv_caps decoder
 *   5. Wire Protocol v2 record framing (including MTLV_OP_LIBRARY_NEW_DATA)
 *   6. Errno -> mv_status mapping & thread-local mv_last_error() isolation
 *   7. End-to-end mock transport:
 *      - Tier-1 shared vs Tier-2 private buffer allocation (Tier-2 > PCI BAR!)
 *      - Multi-slot staging ring streaming write & read across many chunks
 *      - AOT .metallib library loading, function names, pipeline info, object free
 *      - Reverse-order command buffer enqueue & commit ordering
 *      - Shared event signal/query & error propagation
 */
#define _POSIX_C_SOURCE 200809L

#include "metal_virtio.h"
#include "mv_internal.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        exit(1); \
    } \
} while (0)

static uint32_t load_le32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t load_le64(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= ((uint64_t)p[i] << (i * 8));
    return v;
}

/* ---- 1. Alignment & range math ---------------------------------------------------------- */

static void test_alignment_and_range(void) {
    uint64_t out = 0;
    CHECK(mv_align_up_u64(0, 16384, &out) && out == 16384);
    CHECK(mv_align_up_u64(1, 16384, &out) && out == 16384);
    CHECK(mv_align_up_u64(16384, 16384, &out) && out == 16384);
    CHECK(mv_align_up_u64(16385, 16384, &out) && out == 32768);
    CHECK(!mv_align_up_u64(100, 0, &out));
    CHECK(!mv_align_up_u64(UINT64_MAX - 10, 16384, &out));

    CHECK(mv_range_fits(0, 0, 0));
    CHECK(mv_range_fits(0, 100, 100));
    CHECK(mv_range_fits(40, 60, 100));
    CHECK(!mv_range_fits(40, 61, 100));
    CHECK(!mv_range_fits(101, 0, 100));
    CHECK(!mv_range_fits(UINT64_MAX - 5, 10, UINT64_MAX));
}

/* ---- 2. Tier-2 staging slot sizing & chunk planning ------------------------------------- */

static void test_staging_math(void) {
    /* 8 GiB BAR, default request -> 16 MiB slot */
    uint64_t s1 = mv_compute_staging_slot_size(0, 8ull << 30, 16384);
    CHECK(s1 == (16ull << 20));

    /* Small 64 MiB BAR -> clamped to shm_size / 8 = 8 MiB */
    uint64_t s2 = mv_compute_staging_slot_size(32ull << 20, 64ull << 20, 16384);
    CHECK(s2 == (8ull << 20));

    /* Unaligned request -> rounded down to host page size */
    uint64_t s3 = mv_compute_staging_slot_size(50000, 8ull << 30, 16384);
    CHECK(s3 == 49152 && (s3 % 16384) == 0);

    /* Huge request -> capped at 64 MiB */
    uint64_t s4 = mv_compute_staging_slot_size(512ull << 20, 16ull << 30, 16384);
    CHECK(s4 == (64ull << 20));

    /* Chunk planning */
    CHECK(mv_tier2_plan_chunk(0, 16384) == 0);
    CHECK(mv_tier2_plan_chunk(5000, 16384) == 5000);
    CHECK(mv_tier2_plan_chunk(100000, 16384) == 16384);
}

/* ---- 3. Quota token & caps decoding ----------------------------------------------------- */

static void test_quota_and_caps(void) {
    uint8_t tok[32];
    CHECK(!mv_parse_quota_token(NULL, tok));
    CHECK(!mv_parse_quota_token("abcd", tok));
    /* All zeros must be rejected */
    CHECK(!mv_parse_quota_token(
        "0000000000000000000000000000000000000000000000000000000000000000", tok));
    /* Non-hex character rejected */
    CHECK(!mv_parse_quota_token(
        "g000000000000000000000000000000000000000000000000000000000000001", tok));
    /* Valid 64-char hex token */
    CHECK(mv_parse_quota_token(
        "0123456789abcdefABCDEF01234567890123456789abcdefABCDEF0123456789", tok));
    CHECK(tok[0] == 0x01 && tok[1] == 0x23 && tok[8] == 0xAB && tok[31] == 0x89);

    mv_wire_caps raw;
    memset(&raw, 0, sizeof raw);
    mv_device_caps caps;
    /* Bad magic rejected */
    CHECK(mv_decode_caps(&raw, &caps) == MV_ERR_PROTOCOL);

    raw.magic = MV_WIRE_MAGIC;
    raw.version = 1; /* wrong version */
    CHECK(mv_decode_caps(&raw, &caps) == MV_ERR_PROTOCOL);

    raw.version = MV_PROTOCOL_VERSION;
    raw.shm_size = 8ull << 30;
    raw.host_page_size = 16384;
    raw.max_buffer_bindings = 31;
    memcpy(raw.name, "Apple M5 Max", 12);
    raw.max_buffer_length = 64ull << 30;
    raw.recommended_max_working_set_size = 96ull << 30;
    raw.max_threadgroup_memory_length = 32768;
    raw.has_unified_memory = 1;
    raw.location = MV_DEVICE_LOCATION_BUILTIN;
    raw.n_families = 4;
    raw.families[0] = MV_GPU_FAMILY_APPLE9;
    raw.families[1] = MV_GPU_FAMILY_APPLE10;
    raw.families[2] = MV_GPU_FAMILY_METAL3;
    raw.families[3] = MV_GPU_FAMILY_METAL4;

    CHECK(mv_decode_caps(&raw, &caps) == MV_OK);
    CHECK(caps.struct_size == sizeof(mv_device_caps));
    CHECK(strcmp(caps.name, "Apple M5 Max") == 0);
    CHECK(caps.supports_metal3 == 1u);
    CHECK(caps.supports_metal4 == 1u);
    CHECK(caps.max_apple_family == 10u);
    CHECK(caps.host_page_size == 16384u);
}

/* ---- 4. Wire Protocol v2 framing -------------------------------------------------------- */

static void test_wire_framing(void) {
    mv_stream s;
    mv_stream_init(&s);

    /* MTLV_OP_LIBRARY_NEW_DATA with unaligned length (5 bytes -> padded to 8) */
    const uint8_t metallib_bytes[5] = { 'M', 'T', 'L', 'B', 0x01 };
    CHECK(mv_encode_library_new_data(&s, 7, 42, metallib_bytes, sizeof metallib_bytes) == MV_OK);
    /* header(8) + seq(4) + lib_id(4) + len(4) + data(5) + pad(3) = 28 bytes */
    CHECK(s.len == 28u);
    CHECK(load_le32(s.data + 0) == MV_OP_LIBRARY_NEW_DATA);
    CHECK(load_le32(s.data + 4) == 28u);
    CHECK(load_le32(s.data + 8) == 7u);
    CHECK(load_le32(s.data + 12) == 42u);
    CHECK(load_le32(s.data + 16) == 5u);
    CHECK(memcmp(s.data + 20, metallib_bytes, 5) == 0);
    CHECK(s.data[25] == 0 && s.data[26] == 0 && s.data[27] == 0);
    mv_stream_free(&s);

    /* MTLV_OP_PIPELINE_NEW with constants */
    mv_stream_init(&s);
    mv_function_constant consts[2] = {
        { 0, MV_CONST_INT, 3u },
        { 1, MV_CONST_BOOL, 1u },
    };
    CHECK(mv_encode_pipeline_new(&s, 9, 10, 42, "scale", consts, 2) == MV_OK);
    /* header(8) + seq(4) + pipe(4) + lib(4) + nconst(4) + str("scale": 4+5+3=12) + 2*12 = 60 */
    CHECK(s.len == 60u);
    CHECK(load_le32(s.data + 0) == MV_OP_PIPELINE_NEW);
    CHECK(load_le32(s.data + 4) == 60u);
    CHECK(load_le32(s.data + 12) == 10u);
    CHECK(load_le32(s.data + 16) == 42u);
    CHECK(load_le32(s.data + 20) == 2u);
    CHECK(load_le32(s.data + 24) == 5u);
    CHECK(memcmp(s.data + 28, "scale", 5) == 0);
    CHECK(load_le32(s.data + 36) == 0u);
    CHECK(load_le32(s.data + 40) == MV_CONST_INT);
    CHECK(load_le32(s.data + 44) == 3u);
    mv_stream_free(&s);

    /* Reject out-of-range function constant index */
    mv_stream_init(&s);
    mv_function_constant bad_const = { MV_MAX_CONST_INDEX, MV_CONST_INT, 1u };
    CHECK(mv_encode_pipeline_new(&s, 1, 2, 3, "k", &bad_const, 1) == MV_ERR_INVALID_ARGUMENT);
    mv_stream_free(&s);

    /* Ring 0 command buffer stream */
    mv_stream_init(&s);
    CHECK(mv_encode_cb_begin(&s, 100, 100) == MV_OK);
    CHECK(mv_encode_enc_compute(&s, 1) == MV_OK);
    CHECK(mv_encode_set_pipeline(&s, 10) == MV_OK);
    CHECK(mv_encode_set_buffer(&s, 0, 55, 256) == MV_OK);
    uint32_t imm = 12345u;
    CHECK(mv_encode_set_bytes(&s, 1, &imm, 4) == MV_OK);
    CHECK(mv_encode_set_tg_mem(&s, 0, 64) == MV_OK);
    CHECK(mv_encode_barrier(&s) == MV_OK);
    mv_size tg = { 8, 1, 1 }, tptg = { 64, 1, 1 };
    CHECK(mv_encode_dispatch(&s, tg, tptg) == MV_OK);
    CHECK(mv_encode_enc_end(&s) == MV_OK);
    CHECK((s.len % 4u) == 0u);

    /* Unaligned threadgroup memory length must be rejected */
    CHECK(mv_encode_set_tg_mem(&s, 0, 12) == MV_ERR_INVALID_ARGUMENT);
    /* Oversized inline bytes must be rejected */
    CHECK(mv_encode_set_bytes(&s, 0, &imm, MV_MAX_INLINE_BYTES + 1u) == MV_ERR_INVALID_ARGUMENT);
    /* Invalid buffer slot must be rejected */
    CHECK(mv_encode_set_buffer(&s, MV_MAX_BUFFER_SLOTS, 1, 0) == MV_ERR_INVALID_ARGUMENT);
    mv_stream_free(&s);
}

/* ---- 5. Error mapping & thread-local error isolation ------------------------------------ */

static void* error_thread_fn(void* arg) {
    (void)arg;
    CHECK(mv_last_error()[0] == '\0');
    mv_set_error(MV_ERR_TIMEOUT, "worker thread timeout");
    CHECK(strcmp(mv_last_error(), "worker thread timeout") == 0);
    return NULL;
}

static void test_error_mapping_and_tls(void) {
    CHECK(mv_status_from_errno(0) == MV_OK);
    CHECK(mv_status_from_errno(EINVAL) == MV_ERR_INVALID_ARGUMENT);
    CHECK(mv_status_from_errno(ENOENT) == MV_ERR_NO_DEVICE);
    CHECK(mv_status_from_errno(ENOMEM) == MV_ERR_OUT_OF_MEMORY);
    CHECK(mv_status_from_errno(ETIMEDOUT) == MV_ERR_TIMEOUT);
    CHECK(mv_status_from_errno(EACCES) == MV_ERR_QUOTA);
    CHECK(mv_status_from_errno(EPROTO) == MV_ERR_PROTOCOL);
    CHECK(mv_status_from_errno(EIO) == MV_ERR_IO);

    mv_set_error(MV_ERR_COMPILE, "main thread error");
    pthread_t th;
    CHECK(pthread_create(&th, NULL, error_thread_fn, NULL) == 0);
    CHECK(pthread_join(th, NULL) == 0);
    /* Main thread's TLS error must be untouched by worker thread */
    CHECK(strcmp(mv_last_error(), "main thread error") == 0);
}

/* ---- 6. End-to-end mock transport test -------------------------------------------------- */

#define MOCK_MAX_BLOBS 32

typedef struct mock_blob_rec {
    uint32_t res;
    uint8_t* mem;
    uint64_t size;
    bool     mappable;
    bool     in_use;
} mock_blob_rec;

typedef struct mock_transport {
    pthread_mutex_t mu;
    mock_blob_rec   blobs[MOCK_MAX_BLOBS];
    uint32_t        next_res;
    uint32_t        mappable_blobs_created;
    uint32_t        private_blobs_created;
    uint32_t        blit_copies_executed;
    uint32_t        lib_data_loads;
    uint32_t        submitted_order[16];
    uint32_t        submitted_count;
    uint64_t        event_value;
    bool            fail_next_cb;
} mock_transport;

static mock_blob_rec* mock_find_blob(mock_transport* m, uint32_t res) {
    for (int i = 0; i < MOCK_MAX_BLOBS; i++) {
        if (m->blobs[i].in_use && m->blobs[i].res == res) return &m->blobs[i];
    }
    return NULL;
}

static mv_status mock_blob_create(void* vctx, uint64_t aligned_size, bool mappable, mv_blob* out) {
    mock_transport* m = (mock_transport*)vctx;
    pthread_mutex_lock(&m->mu);
    int slot = -1;
    for (int i = 0; i < MOCK_MAX_BLOBS; i++) {
        if (!m->blobs[i].in_use) { slot = i; break; }
    }
    if (slot < 0) {
        pthread_mutex_unlock(&m->mu);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "mock blob table full");
        return MV_ERR_OUT_OF_MEMORY;
    }
    uint8_t* mem = (uint8_t*)calloc(1, (size_t)aligned_size);
    if (!mem) {
        pthread_mutex_unlock(&m->mu);
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "mock calloc failed");
        return MV_ERR_OUT_OF_MEMORY;
    }
    uint32_t res = ++m->next_res;
    m->blobs[slot].res = res;
    m->blobs[slot].mem = mem;
    m->blobs[slot].size = aligned_size;
    m->blobs[slot].mappable = mappable;
    m->blobs[slot].in_use = true;
    if (mappable) m->mappable_blobs_created++;
    else m->private_blobs_created++;

    out->bo = res;
    out->res = res;
    out->size = aligned_size;
    out->mapped = mappable;
    out->map = mappable ? mem : NULL; /* Tier-2 private blobs have NULL guest mapping! */
    pthread_mutex_unlock(&m->mu);
    return MV_OK;
}

static void mock_blob_destroy(void* vctx, mv_blob* blob) {
    mock_transport* m = (mock_transport*)vctx;
    pthread_mutex_lock(&m->mu);
    mock_blob_rec* rec = mock_find_blob(m, blob->res);
    if (rec) {
        free(rec->mem);
        memset(rec, 0, sizeof *rec);
    }
    pthread_mutex_unlock(&m->mu);
    memset(blob, 0, sizeof *blob);
}

static mv_status mock_query(void* vctx, const uint8_t* payload, size_t len,
                            uint8_t** out_data, size_t* out_len, int32_t* out_host_err) {
    mock_transport* m = (mock_transport*)vctx;
    CHECK(len >= 12u);
    uint32_t op = load_le32(payload);
    *out_data = NULL;
    *out_len = 0;
    *out_host_err = 0;

    pthread_mutex_lock(&m->mu);
    if (op == MV_OP_LIBRARY_NEW_DATA) {
        uint32_t data_len = load_le32(payload + 16);
        if (data_len < 4 || memcmp(payload + 20, "MTLB", 4) != 0) {
            *out_host_err = -1;
            const char* err = "invalid metallib magic";
            *out_data = (uint8_t*)malloc(strlen(err) + 1);
            memcpy(*out_data, err, strlen(err) + 1);
            *out_len = strlen(err) + 1;
        } else {
            m->lib_data_loads++;
        }
    } else if (op == MV_OP_LIBRARY_NAMES) {
        const char names[] = "vadd\0scale\0";
        *out_data = (uint8_t*)malloc(sizeof names - 1);
        memcpy(*out_data, names, sizeof names - 1);
        *out_len = sizeof names - 1;
    } else if (op == MV_OP_PIPELINE_NEW) {
        mv_wire_pipeline_info info = { 1024u, 32u, 256u, 0u };
        *out_data = (uint8_t*)malloc(sizeof info);
        memcpy(*out_data, &info, sizeof info);
        *out_len = sizeof info;
    } else if (op == MV_OP_MEMORY_INFO) {
        uint64_t mem[2] = { 1024ull * 1024ull, 64ull << 30 };
        *out_data = (uint8_t*)malloc(sizeof mem);
        memcpy(*out_data, mem, sizeof mem);
        *out_len = sizeof mem;
    } else if (op == MV_OP_EVENT_QUERY) {
        *out_data = (uint8_t*)malloc(8);
        memcpy(*out_data, &m->event_value, 8);
        *out_len = 8;
    }
    pthread_mutex_unlock(&m->mu);
    return MV_OK;
}

static mv_status mock_submit_cb(void* vctx, const uint8_t* payload, size_t len,
                                uint32_t cb_seq, uint32_t status_slot, int* out_fence_fd) {
    mock_transport* m = (mock_transport*)vctx;
    (void)status_slot;
    pthread_mutex_lock(&m->mu);

    if (m->fail_next_cb) {
        m->fail_next_cb = false;
        *out_fence_fd = 999; /* sentinel meaning failed CB */
        pthread_mutex_unlock(&m->mu);
        return MV_OK;
    }

    size_t off = 0;
    while (off + 8u <= len) {
        uint32_t op = load_le32(payload + off);
        uint32_t rlen = load_le32(payload + off + 4u);
        CHECK(rlen >= 8u && (rlen % 4u) == 0u && off + rlen <= len);
        const uint8_t* body = payload + off + 8u;

        if (op == MV_OP_BLIT_COPY) {
            uint32_t src_res = load_le32(body + 0);
            uint32_t dst_res = load_le32(body + 4);
            uint64_t src_off = load_le64(body + 8);
            uint64_t dst_off = load_le64(body + 16);
            uint64_t sz = load_le64(body + 24);
            mock_blob_rec* srec = mock_find_blob(m, src_res);
            mock_blob_rec* drec = mock_find_blob(m, dst_res);
            CHECK(srec && drec);
            CHECK(mv_range_fits(src_off, sz, srec->size));
            CHECK(mv_range_fits(dst_off, sz, drec->size));
            memcpy(drec->mem + dst_off, srec->mem + src_off, (size_t)sz);
            m->blit_copies_executed++;
        } else if (op == MV_OP_BLIT_FILL) {
            uint32_t dst_res = load_le32(body + 0);
            uint8_t val = (uint8_t)load_le32(body + 4);
            uint64_t dst_off = load_le64(body + 8);
            uint64_t flen = load_le64(body + 16);
            mock_blob_rec* drec = mock_find_blob(m, dst_res);
            CHECK(drec && mv_range_fits(dst_off, flen, drec->size));
            memset(drec->mem + dst_off, val, (size_t)flen);
        } else if (op == MV_OP_SET_BYTES) {
            /* Record ordering tag for reverse-commit order test */
            uint32_t tag = load_le32(body + 8);
            if (m->submitted_count < 16u) {
                m->submitted_order[m->submitted_count++] = tag;
            }
        } else if (op == MV_OP_EVENT_SIGNAL) {
            m->event_value = load_le64(body + 8);
        }
        off += rlen;
    }

    *out_fence_fd = (int)cb_seq;
    pthread_mutex_unlock(&m->mu);
    return MV_OK;
}

static mv_status mock_wait_fence(void* vctx, int fence_fd, uint32_t cb_seq, uint32_t status_slot,
                                 int32_t* out_err, char out_msg[56]) {
    (void)vctx;
    (void)cb_seq;
    (void)status_slot;
    if (fence_fd == 999) {
        *out_err = -1;
        snprintf(out_msg, 56, "simulated GPU fault");
    } else {
        *out_err = 0;
        out_msg[0] = '\0';
    }
    return MV_OK;
}

static void mock_close(void* vctx) {
    mock_transport* m = (mock_transport*)vctx;
    for (int i = 0; i < MOCK_MAX_BLOBS; i++) {
        if (m->blobs[i].in_use) {
            free(m->blobs[i].mem);
            m->blobs[i].in_use = false;
        }
    }
    pthread_mutex_destroy(&m->mu);
}

static const mv_transport_ops g_mock_ops = {
    .blob_create     = mock_blob_create,
    .blob_destroy    = mock_blob_destroy,
    .query           = mock_query,
    .submit_cb       = mock_submit_cb,
    .wait_fence      = mock_wait_fence,
    .close_transport = mock_close,
};

static void test_mock_end_to_end(void) {
    mock_transport mock;
    memset(&mock, 0, sizeof mock);
    pthread_mutex_init(&mock.mu, NULL);

    /* Simulate a small 256 KiB PCI BAR so a 512 KiB Tier-2 buffer MUST exceed the BAR! */
    mv_device_caps caps;
    memset(&caps, 0, sizeof caps);
    caps.struct_size = sizeof caps;
    caps.protocol_version = MV_PROTOCOL_VERSION;
    caps.shm_size = 256u * 1024u;
    caps.host_page_size = 16384u;
    caps.max_buffer_bindings = 31u;
    snprintf(caps.name, sizeof caps.name, "Mock Apple Silicon");
    caps.max_buffer_length = 64ull << 30;
    caps.recommended_max_working_set_size = 64ull << 30;
    caps.max_threadgroup_memory_length = 32768u;
    caps.has_unified_memory = 1u;
    caps.supports_metal3 = 1u;
    caps.supports_metal4 = 1u;
    caps.max_apple_family = 10u;
    caps.n_families = 2u;
    caps.families[0] = MV_GPU_FAMILY_APPLE10;
    caps.families[1] = MV_GPU_FAMILY_METAL4;

    mv_device* dev = NULL;
    /* 4 staging slots x 32 KiB each (clamped to shm_size / 8 = 32 KiB) */
    CHECK(mv_device_open_with_transport(&caps, &g_mock_ops, &mock, 4u, 32768u, &dev) == MV_OK);
    CHECK(mv_device_supports_family(dev, MV_GPU_FAMILY_METAL4));
    CHECK(!mv_device_supports_family(dev, MV_GPU_FAMILY_APPLE7));

    /* Memory info query */
    mv_memory_info mem_info;
    CHECK(mv_device_query_memory_info(dev, &mem_info) == MV_OK);
    CHECK(mem_info.current_allocated_size == 1024ull * 1024ull);

    /* Tier-1 shared buffer larger than PCI BAR (256 KiB) must be refused */
    mv_buffer* too_big_t1 = NULL;
    CHECK(mv_buffer_new(dev, 512u * 1024u, MV_BUFFER_TIER1_SHARED, &too_big_t1) == MV_ERR_OUT_OF_MEMORY);
    CHECK(too_big_t1 == NULL);

    /* Tier-2 private buffer LARGER than PCI BAR (512 KiB > 256 KiB) succeeds! */
    const uint64_t t2_len = 512u * 1024u - 123u; /* intentionally unaligned length */
    mv_buffer* t2 = NULL;
    CHECK(mv_buffer_new(dev, t2_len, MV_BUFFER_TIER2_PRIVATE, &t2) == MV_OK);
    CHECK(mv_buffer_contents(t2) == NULL);
    CHECK(mv_buffer_length(t2) == t2_len);
    CHECK(mv_buffer_aligned_size(t2) == 512u * 1024u);
    CHECK(mv_buffer_tier_of(t2) == MV_BUFFER_TIER2_PRIVATE);
    CHECK(mock.private_blobs_created == 1u);

    /* Multi-chunk streaming write across 4-slot 32 KiB staging ring (16 chunks!) */
    uint8_t* src = (uint8_t*)malloc((size_t)t2_len);
    uint8_t* dst = (uint8_t*)calloc(1, (size_t)t2_len);
    CHECK(src && dst);
    for (uint64_t i = 0; i < t2_len; i++) src[i] = (uint8_t)((i * 131u + 17u) & 0xFFu);

    CHECK(mv_buffer_write(t2, 0, src, t2_len) == MV_OK);
    /* Staging ring must allocate at most 4 reusable slots, not 16! */
    CHECK(mock.mappable_blobs_created == 4u);
    CHECK(mock.blit_copies_executed == 16u);

    /* Multi-chunk streaming readback and bit-exact verification */
    CHECK(mv_buffer_read(t2, 0, dst, t2_len) == MV_OK);
    CHECK(memcmp(src, dst, (size_t)t2_len) == 0);
    /* Staging ring slots were reused (no new mappable blobs created on read!) */
    CHECK(mock.mappable_blobs_created == 4u);
    CHECK(mock.blit_copies_executed == 32u);

    /* Partial offset write/read on Tier-2 */
    const uint8_t patch[19] = "metal-virtio-tier2";
    uint8_t patch_out[19] = {0};
    CHECK(mv_buffer_write(t2, 100000u, patch, sizeof patch) == MV_OK);
    CHECK(mv_buffer_read(t2, 100000u, patch_out, sizeof patch_out) == MV_OK);
    CHECK(memcmp(patch, patch_out, sizeof patch) == 0);

    /* Out-of-bounds Tier-2 write/read rejected */
    CHECK(mv_buffer_write(t2, t2_len - 4u, patch, 8u) == MV_ERR_INVALID_ARGUMENT);
    CHECK(mv_buffer_read(t2, t2_len + 1u, patch_out, 1u) == MV_ERR_INVALID_ARGUMENT);

    free(src);
    free(dst);
    mv_buffer_release(t2);

    /* Tier-1 shared buffer direct zero-copy read/write */
    mv_buffer* t1 = NULL;
    CHECK(mv_buffer_new(dev, 4096u, MV_BUFFER_TIER1_SHARED, &t1) == MV_OK);
    CHECK(mv_buffer_contents(t1) != NULL);
    const uint32_t word = 0xDEADBEEFu;
    uint32_t word_out = 0;
    CHECK(mv_buffer_write(t1, 64u, &word, sizeof word) == MV_OK);
    CHECK(mv_buffer_read(t1, 64u, &word_out, sizeof word_out) == MV_OK);
    CHECK(word_out == word);
    mv_buffer_release(t1);

    /* AOT .metallib loading (bad magic fails with MV_ERR_COMPILE; valid succeeds) */
    mv_library* bad_lib = NULL;
    CHECK(mv_library_new_with_data(dev, "NOPE", 4u, &bad_lib) == MV_ERR_COMPILE);
    CHECK(bad_lib == NULL);
    CHECK(strstr(mv_last_error(), "metallib") != NULL);

    mv_library* lib = NULL;
    const uint8_t fake_metallib[12] = { 'M', 'T', 'L', 'B', 1, 2, 3, 4, 5, 6, 7, 8 };
    CHECK(mv_library_new_with_data(dev, fake_metallib, sizeof fake_metallib, &lib) == MV_OK);
    CHECK(mock.lib_data_loads == 1u);

    size_t names_len = 0;
    CHECK(mv_library_get_function_names(lib, NULL, 0, &names_len) == MV_OK);
    CHECK(names_len == 11u);
    char names_buf[32];
    CHECK(mv_library_get_function_names(lib, names_buf, sizeof names_buf, &names_len) == MV_OK);
    CHECK(strcmp(names_buf, "vadd") == 0);
    CHECK(strcmp(names_buf + 5, "scale") == 0);

    mv_function* fn = NULL;
    CHECK(mv_function_new(lib, "vadd", NULL, 0, &fn) == MV_OK);
    CHECK(strcmp(mv_function_name(fn), "vadd") == 0);

    mv_pipeline* pipe = NULL;
    CHECK(mv_pipeline_new(dev, fn, &pipe) == MV_OK);
    mv_pipeline_info pinfo;
    CHECK(mv_pipeline_get_info(pipe, &pinfo) == MV_OK);
    CHECK(pinfo.max_total_threads_per_threadgroup == 1024u);
    CHECK(pinfo.thread_execution_width == 32u);
    CHECK(pinfo.static_threadgroup_memory_length == 256u);

    mv_pipeline_release(pipe);
    mv_function_release(fn);
    mv_library_release(lib);

    /* Reverse-order command buffer commit must preserve enqueue order */
    mv_command_queue* q = NULL;
    CHECK(mv_command_queue_new(dev, &q) == MV_OK);
    mv_command_buffer* cbs[4];
    for (int i = 0; i < 4; i++) {
        CHECK(mv_command_buffer_new(q, &cbs[i]) == MV_OK);
        CHECK(mv_command_buffer_enqueue(cbs[i]) == MV_OK);
        mv_compute_encoder* enc = NULL;
        CHECK(mv_compute_encoder_new(cbs[i], MV_DISPATCH_SERIAL, &enc) == MV_OK);
        uint32_t tag = (uint32_t)(i + 1);
        CHECK(mv_compute_encoder_set_bytes(enc, &tag, sizeof tag, 0) == MV_OK);
        CHECK(mv_compute_encoder_end(enc) == MV_OK);
        mv_compute_encoder_release(enc);
    }
    for (int i = 3; i >= 0; i--) {
        CHECK(mv_command_buffer_commit(cbs[i]) == MV_OK);
    }
    for (int i = 0; i < 4; i++) {
        CHECK(mv_command_buffer_wait_until_completed(cbs[i]) == MV_OK);
        CHECK(mv_command_buffer_get_status(cbs[i]) == MV_CB_STATUS_COMPLETED);
        mv_command_buffer_release(cbs[i]);
    }
    CHECK(mock.submitted_count == 4u);
    CHECK(mock.submitted_order[0] == 1u && mock.submitted_order[1] == 2u &&
          mock.submitted_order[2] == 3u && mock.submitted_order[3] == 4u);

    /* Shared event signal + wait */
    mv_shared_event* ev = NULL;
    CHECK(mv_shared_event_new(dev, &ev) == MV_OK);
    mv_command_buffer* sig_cb = NULL;
    CHECK(mv_command_buffer_new(q, &sig_cb) == MV_OK);
    CHECK(mv_command_buffer_encode_signal_event(sig_cb, ev, 99u) == MV_OK);
    CHECK(mv_command_buffer_commit(sig_cb) == MV_OK);
    CHECK(mv_command_buffer_wait_until_completed(sig_cb) == MV_OK);
    CHECK(mv_shared_event_wait(ev, 99u, 1000u) == MV_OK);
    uint64_t ev_val = 0;
    CHECK(mv_shared_event_signaled_value(ev, &ev_val) == MV_OK && ev_val == 99u);
    mv_command_buffer_release(sig_cb);
    mv_shared_event_release(ev);

    /* Simulated GPU execution error propagation */
    mock.fail_next_cb = true;
    mv_command_buffer* err_cb = NULL;
    CHECK(mv_command_buffer_new(q, &err_cb) == MV_OK);
    CHECK(mv_command_buffer_commit(err_cb) == MV_OK);
    CHECK(mv_command_buffer_wait_until_completed(err_cb) == MV_ERR_EXECUTION);
    CHECK(mv_command_buffer_get_status(err_cb) == MV_CB_STATUS_ERROR);
    CHECK(strstr(mv_command_buffer_error(err_cb), "simulated GPU fault") != NULL);
    mv_command_buffer_release(err_cb);

    mv_command_queue_release(q);
    mv_device_close(dev);
}

int main(void) {
    test_alignment_and_range();
    test_staging_math();
    test_quota_and_caps();
    test_wire_framing();
    test_error_mapping_and_tls();
    test_mock_end_to_end();
    printf("test_unit: all tests PASSED\n");
    return 0;
}
