/*
 * mv_wire.c - Wire Protocol v2 framing, alignment, Tier-2 staging math, and caps decoding
 */
#define _POSIX_C_SOURCE 200809L

#include "mv_internal.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>

/* ---- Little-endian serialization helpers ------------------------------------------------ */

static void store_le32(uint8_t* dst, uint32_t v) {
    dst[0] = (uint8_t)(v & 0xFFu);
    dst[1] = (uint8_t)((v >> 8) & 0xFFu);
    dst[2] = (uint8_t)((v >> 16) & 0xFFu);
    dst[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static void store_le64(uint8_t* dst, uint64_t v) {
    for (int i = 0; i < 8; i++) {
        dst[i] = (uint8_t)((v >> (i * 8)) & 0xFFu);
    }
}

/* ---- Dynamic byte stream ---------------------------------------------------------------- */

void mv_stream_init(mv_stream* s) {
    s->data = NULL;
    s->len = 0;
    s->cap = 0;
}

void mv_stream_free(mv_stream* s) {
    free(s->data);
    s->data = NULL;
    s->len = 0;
    s->cap = 0;
}

mv_status mv_stream_reserve(mv_stream* s, size_t additional) {
    if (additional > SIZE_MAX - s->len) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "wire stream length overflow");
        return MV_ERR_OUT_OF_MEMORY;
    }
    size_t need = s->len + additional;
    if (need <= s->cap) return MV_OK;

    size_t new_cap = s->cap ? s->cap : 256u;
    while (new_cap < need) {
        if (new_cap > SIZE_MAX / 2u) {
            new_cap = need;
            break;
        }
        new_cap *= 2u;
    }
    uint8_t* p = (uint8_t*)realloc(s->data, new_cap);
    if (!p) {
        mv_set_error(MV_ERR_OUT_OF_MEMORY, "failed to allocate %zu bytes for wire stream", new_cap);
        return MV_ERR_OUT_OF_MEMORY;
    }
    s->data = p;
    s->cap = new_cap;
    return MV_OK;
}

mv_status mv_stream_put_bytes(mv_stream* s, const void* src, size_t n) {
    if (n == 0) return MV_OK;
    if (!src) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null byte buffer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_status st = mv_stream_reserve(s, n);
    if (st != MV_OK) return st;
    memcpy(s->data + s->len, src, n);
    s->len += n;
    return MV_OK;
}

mv_status mv_stream_put_u32(mv_stream* s, uint32_t v) {
    uint8_t buf[4];
    store_le32(buf, v);
    return mv_stream_put_bytes(s, buf, sizeof buf);
}

mv_status mv_stream_put_u64(mv_stream* s, uint64_t v) {
    uint8_t buf[8];
    store_le64(buf, v);
    return mv_stream_put_bytes(s, buf, sizeof buf);
}

mv_status mv_stream_pad4(mv_stream* s) {
    static const uint8_t zeros[4] = {0, 0, 0, 0};
    size_t rem = s->len % 4u;
    if (rem == 0) return MV_OK;
    return mv_stream_put_bytes(s, zeros, 4u - rem);
}

mv_status mv_stream_put_str(mv_stream* s, const char* str, size_t len) {
    if (len > UINT32_MAX) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "wire string exceeds 32-bit length");
        return MV_ERR_INVALID_ARGUMENT;
    }
    mv_status st = mv_stream_put_u32(s, (uint32_t)len);
    if (st != MV_OK) return st;
    st = mv_stream_put_bytes(s, str, len);
    if (st != MV_OK) return st;
    return mv_stream_pad4(s);
}

mv_status mv_stream_begin_record(mv_stream* s, uint32_t op, size_t* out_offset) {
    *out_offset = s->len;
    mv_status st = mv_stream_put_u32(s, op);
    if (st != MV_OK) return st;
    return mv_stream_put_u32(s, 0);
}

mv_status mv_stream_end_record(mv_stream* s, size_t offset) {
    mv_status st = mv_stream_pad4(s);
    if (st != MV_OK) return st;
    if (s->len < offset + 8u || (s->len - offset) > UINT32_MAX) {
        mv_set_error(MV_ERR_PROTOCOL, "invalid wire record size");
        return MV_ERR_PROTOCOL;
    }
    uint32_t rec_len = (uint32_t)(s->len - offset);
    store_le32(s->data + offset + 4u, rec_len);
    return MV_OK;
}

/* ---- Ring 1 query encoders -------------------------------------------------------------- */

mv_status mv_encode_setup(mv_stream* s, uint32_t seq, uint32_t reply_res, uint32_t status_res) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_SETUP, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, reply_res);
    if (st == MV_OK) st = mv_stream_put_u32(s, status_res);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_quota_attach(mv_stream* s, uint32_t seq, const uint8_t token[32]) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_QUOTA_ATTACH, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_bytes(s, token, 32u);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_library_new_data(mv_stream* s, uint32_t seq, uint32_t lib_id,
                                     const void* data, size_t len) {
    if (!data || len == 0 || len > UINT32_MAX) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "metallib data must be non-empty and <= 4 GiB");
        return MV_ERR_INVALID_ARGUMENT;
    }
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_LIBRARY_NEW_DATA, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, lib_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, (uint32_t)len);
    if (st == MV_OK) st = mv_stream_put_bytes(s, data, len);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_library_new_source(mv_stream* s, uint32_t seq, uint32_t lib_id,
                                       const char* source, size_t source_len,
                                       const mv_compile_options* opts) {
    if (!source || source_len == 0) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "MSL source must be non-empty");
        return MV_ERR_INVALID_ARGUMENT;
    }
    uint32_t lang_ver = 0;
    uint32_t n_macros = 0;
    const mv_macro* macros = NULL;
    if (opts) {
        if (opts->struct_size != 0 && opts->struct_size != sizeof(mv_compile_options)) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "invalid mv_compile_options.struct_size");
            return MV_ERR_INVALID_ARGUMENT;
        }
        lang_ver = opts->language_version;
        n_macros = opts->macro_count;
        macros = opts->macros;
        if (n_macros > 0 && !macros) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "macro_count > 0 with NULL macros pointer");
            return MV_ERR_INVALID_ARGUMENT;
        }
    }

    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_LIBRARY_NEW, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, lib_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, lang_ver);
    if (st == MV_OK) st = mv_stream_put_u32(s, n_macros);
    for (uint32_t i = 0; st == MV_OK && i < n_macros; i++) {
        if (!macros[i].name || !macros[i].value) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "macro[%u] has NULL name or value", i);
            return MV_ERR_INVALID_ARGUMENT;
        }
        st = mv_stream_put_str(s, macros[i].name, strlen(macros[i].name));
        if (st == MV_OK) st = mv_stream_put_str(s, macros[i].value, strlen(macros[i].value));
    }
    if (st == MV_OK) st = mv_stream_put_str(s, source, source_len);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_library_names(mv_stream* s, uint32_t seq, uint32_t lib_id) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_LIBRARY_NAMES, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, lib_id);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_pipeline_new(mv_stream* s, uint32_t seq, uint32_t pipe_id, uint32_t lib_id,
                                 const char* fn_name, const mv_function_constant* consts,
                                 uint32_t const_count) {
    if (!fn_name || !fn_name[0]) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "function name must be non-empty");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (const_count > 0 && !consts) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "constant_count > 0 with NULL constants pointer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    for (uint32_t i = 0; i < const_count; i++) {
        if (consts[i].index >= MV_MAX_CONST_INDEX) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "function constant index %u >= %u",
                         consts[i].index, MV_MAX_CONST_INDEX);
            return MV_ERR_INVALID_ARGUMENT;
        }
        if (consts[i].type != MV_CONST_SHORT && consts[i].type != MV_CONST_INT &&
            consts[i].type != MV_CONST_BOOL) {
            mv_set_error(MV_ERR_INVALID_ARGUMENT, "invalid function constant type %d",
                         (int)consts[i].type);
            return MV_ERR_INVALID_ARGUMENT;
        }
    }

    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_PIPELINE_NEW, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, pipe_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, lib_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, const_count);
    if (st == MV_OK) st = mv_stream_put_str(s, fn_name, strlen(fn_name));
    for (uint32_t i = 0; st == MV_OK && i < const_count; i++) {
        st = mv_stream_put_u32(s, consts[i].index);
        if (st == MV_OK) st = mv_stream_put_u32(s, (uint32_t)consts[i].type);
        if (st == MV_OK) st = mv_stream_put_u32(s, consts[i].value);
    }
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_event_new(mv_stream* s, uint32_t seq, uint32_t event_id) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_EVENT_NEW, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, event_id);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_event_query(mv_stream* s, uint32_t seq, uint32_t event_id) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_EVENT_QUERY, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, event_id);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_object_free(mv_stream* s, uint32_t seq, uint32_t obj_type, uint32_t obj_id) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_OBJECT_FREE, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, obj_type);
    if (st == MV_OK) st = mv_stream_put_u32(s, obj_id);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_memory_info(mv_stream* s, uint32_t seq) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_MEMORY_INFO, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, seq);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

/* ---- Ring 0 command buffer encoders ----------------------------------------------------- */

mv_status mv_encode_cb_begin(mv_stream* s, uint32_t cb_seq, uint32_t status_slot) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_CB_BEGIN, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, cb_seq);
    if (st == MV_OK) st = mv_stream_put_u32(s, status_slot);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_enc_compute(mv_stream* s, uint32_t concurrent) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_ENC_COMPUTE, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, concurrent ? 1u : 0u);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_set_pipeline(mv_stream* s, uint32_t pipe_id) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_SET_PIPELINE, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, pipe_id);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_set_buffer(mv_stream* s, uint32_t index, uint32_t res_id, uint64_t offset) {
    if (index >= MV_MAX_BUFFER_SLOTS) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "buffer bind index %u >= %u", index, MV_MAX_BUFFER_SLOTS);
        return MV_ERR_INVALID_ARGUMENT;
    }
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_SET_BUFFER, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, index);
    if (st == MV_OK) st = mv_stream_put_u32(s, res_id);
    if (st == MV_OK) st = mv_stream_put_u64(s, offset);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_set_bytes(mv_stream* s, uint32_t index, const void* bytes, uint32_t len) {
    if (index >= MV_MAX_BUFFER_SLOTS) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "set_bytes index %u >= %u", index, MV_MAX_BUFFER_SLOTS);
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (len > MV_MAX_INLINE_BYTES) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "set_bytes length %u > %u", len, MV_MAX_INLINE_BYTES);
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (len > 0 && !bytes) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "set_bytes with NULL data pointer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_SET_BYTES, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, index);
    if (st == MV_OK) st = mv_stream_put_u32(s, len);
    if (st == MV_OK) st = mv_stream_put_bytes(s, bytes, len);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_set_tg_mem(mv_stream* s, uint32_t index, uint32_t len) {
    if (index >= MV_MAX_BUFFER_SLOTS) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "threadgroup memory index %u >= %u",
                     index, MV_MAX_BUFFER_SLOTS);
        return MV_ERR_INVALID_ARGUMENT;
    }
    if ((len % 16u) != 0u) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "threadgroup memory length %u must be 16-byte aligned", len);
        return MV_ERR_INVALID_ARGUMENT;
    }
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_SET_TG_MEM, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, index);
    if (st == MV_OK) st = mv_stream_put_u32(s, len);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_dispatch(mv_stream* s, mv_size tg, mv_size tptg) {
    if (tptg.width == 0 || tptg.height == 0 || tptg.depth == 0) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "threads_per_threadgroup dimensions must be >= 1");
        return MV_ERR_INVALID_ARGUMENT;
    }
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_DISPATCH, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, tg.width);
    if (st == MV_OK) st = mv_stream_put_u32(s, tg.height);
    if (st == MV_OK) st = mv_stream_put_u32(s, tg.depth);
    if (st == MV_OK) st = mv_stream_put_u32(s, tptg.width);
    if (st == MV_OK) st = mv_stream_put_u32(s, tptg.height);
    if (st == MV_OK) st = mv_stream_put_u32(s, tptg.depth);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_barrier(mv_stream* s) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_BARRIER, &at);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_enc_blit(mv_stream* s) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_ENC_BLIT, &at);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_blit_copy(mv_stream* s, uint32_t src_res, uint32_t dst_res,
                              uint64_t src_off, uint64_t dst_off, uint64_t size) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_BLIT_COPY, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, src_res);
    if (st == MV_OK) st = mv_stream_put_u32(s, dst_res);
    if (st == MV_OK) st = mv_stream_put_u64(s, src_off);
    if (st == MV_OK) st = mv_stream_put_u64(s, dst_off);
    if (st == MV_OK) st = mv_stream_put_u64(s, size);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_blit_fill(mv_stream* s, uint32_t res_id, uint8_t value,
                              uint64_t off, uint64_t len) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_BLIT_FILL, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, res_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, (uint32_t)value);
    if (st == MV_OK) st = mv_stream_put_u64(s, off);
    if (st == MV_OK) st = mv_stream_put_u64(s, len);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_enc_end(mv_stream* s) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_ENC_END, &at);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_event_signal(mv_stream* s, uint32_t event_id, uint64_t value) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_EVENT_SIGNAL, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, event_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, 0);
    if (st == MV_OK) st = mv_stream_put_u64(s, value);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

mv_status mv_encode_event_wait(mv_stream* s, uint32_t event_id, uint64_t value) {
    size_t at = 0;
    mv_status st = mv_stream_begin_record(s, MV_OP_EVENT_WAIT, &at);
    if (st == MV_OK) st = mv_stream_put_u32(s, event_id);
    if (st == MV_OK) st = mv_stream_put_u32(s, 0);
    if (st == MV_OK) st = mv_stream_put_u64(s, value);
    if (st == MV_OK) st = mv_stream_end_record(s, at);
    return st;
}

/* ---- Alignment, range, staging, quota & capability helpers ------------------------------ */

bool mv_align_up_u64(uint64_t value, uint64_t alignment, uint64_t* out) {
    if (!out || alignment == 0) return false;
    uint64_t v = value ? value : 1u;
    uint64_t rem = v % alignment;
    if (rem == 0) {
        *out = v;
        return true;
    }
    uint64_t add = alignment - rem;
    if (v > UINT64_MAX - add) return false;
    *out = v + add;
    return true;
}

bool mv_range_fits(uint64_t offset, uint64_t length, uint64_t total) {
    return offset <= total && length <= (total - offset);
}

uint64_t mv_compute_staging_slot_size(uint64_t requested, uint64_t shm_size, uint32_t page_size) {
    uint64_t page = page_size ? (uint64_t)page_size : (uint64_t)MV_WIRE_DEFAULT_PAGE;
    uint64_t target = requested ? requested : (uint64_t)MV_STAGING_DEFAULT_SLOT;
    uint64_t max_slot = shm_size >= 8u * page ? (shm_size / 8u) : page;
    if (max_slot > (64ull << 20)) max_slot = 64ull << 20;
    if (target > max_slot) target = max_slot;
    if (target < page) target = page;
    /* Round down to a multiple of host page size, keeping at least one page. */
    uint64_t aligned = (target / page) * page;
    return aligned >= page ? aligned : page;
}

uint64_t mv_tier2_plan_chunk(uint64_t remaining, uint64_t slot_size) {
    if (remaining == 0 || slot_size == 0) return 0;
    return remaining < slot_size ? remaining : slot_size;
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

bool mv_parse_quota_token(const char* hex, uint8_t out[32]) {
    if (!hex || !out) return false;
    bool nonzero = false;
    for (int i = 0; i < 32; i++) {
        int hi = hex_nibble(hex[i * 2]);
        int lo = hi >= 0 ? hex_nibble(hex[i * 2 + 1]) : -1;
        if (hi < 0 || lo < 0) return false;
        out[i] = (uint8_t)((hi << 4) | lo);
        if (out[i] != 0) nonzero = true;
    }
    return hex[64] == '\0' && nonzero;
}

mv_status mv_decode_caps(const mv_wire_caps* raw, mv_device_caps* out) {
    if (!raw || !out) {
        mv_set_error(MV_ERR_INVALID_ARGUMENT, "null caps pointer");
        return MV_ERR_INVALID_ARGUMENT;
    }
    if (raw->magic != MV_WIRE_MAGIC) {
        mv_set_error(MV_ERR_PROTOCOL, "unexpected capset magic 0x%08x (expected 0x%08x)",
                     raw->magic, MV_WIRE_MAGIC);
        return MV_ERR_PROTOCOL;
    }
    if (raw->version != MV_PROTOCOL_VERSION) {
        mv_set_error(MV_ERR_PROTOCOL, "unsupported wire protocol version %u (expected %u)",
                     raw->version, MV_PROTOCOL_VERSION);
        return MV_ERR_PROTOCOL;
    }

    memset(out, 0, sizeof *out);
    out->struct_size = (uint32_t)sizeof(mv_device_caps);
    out->protocol_version = raw->version;
    out->shm_size = raw->shm_size;
    out->host_page_size = raw->host_page_size ? raw->host_page_size : MV_WIRE_DEFAULT_PAGE;
    out->max_buffer_bindings = raw->max_buffer_bindings ? raw->max_buffer_bindings : MV_MAX_BUFFER_SLOTS;
    memcpy(out->name, raw->name, MV_DEVICE_NAME_MAX - 1u);
    out->name[MV_DEVICE_NAME_MAX - 1u] = '\0';
    out->max_buffer_length = raw->max_buffer_length;
    out->recommended_max_working_set_size = raw->recommended_max_working_set_size;
    out->max_threadgroup_memory_length = raw->max_threadgroup_memory_length;
    out->has_unified_memory = raw->has_unified_memory ? 1u : 0u;
    out->location = raw->location;

    uint32_t count = raw->n_families <= MV_MAX_FAMILIES ? raw->n_families : MV_MAX_FAMILIES;
    out->n_families = count;
    for (uint32_t i = 0; i < count; i++) {
        int32_t f = raw->families[i];
        out->families[i] = f;
        if (f == MV_GPU_FAMILY_METAL3) out->supports_metal3 = 1u;
        if (f == MV_GPU_FAMILY_METAL4) out->supports_metal4 = 1u;
        if (f >= 1001 && f <= 1020) {
            uint32_t apple = (uint32_t)(f - 1000);
            if (apple > out->max_apple_family) out->max_apple_family = apple;
        }
    }
    return MV_OK;
}
