/* Wire format of the metal-cpp message path: one ring-1 query (MTLV_OP_MSG_BATCH) carries a batch
 * of messages; the host runs them in order and replies for the last one. Little-endian; strings
 * and byte fields are a u32 length followed by the bytes, padded to 4.
 *
 *   batch:   u32 batch flags, u32 ndefs, then per definition: u32 id, str name;
 *            u32 count, then count messages
 *   message: u32 flags, u64 receiver handle, u64 result handle, u32 selector id, u32 class id
 *            (0 = none), u32 nargs, then per argument: u32 kind, u32 len, bytes
 *   reply:   u32 kind, u32 len, bytes, u32 nout, then per out-parameter: u32 arg index, u32 present;
 *            u32 nbytes, then per byte output: u32 arg index, u32 len, bytes;
 *            u64 events posted so far (see below)
 *
 * Pointer arguments whose size another argument determines (setBytes, texture replaceRegion and
 * getBytes, function constant values) follow mtlcpp_mem_rules below. Both sides compute the size
 * with the same function; the host refuses bytes that do not cover it and returns exactly that
 * many bytes for an output.
 *
 * Names (selectors, class names, function names) are sent once per context: a batch defines the
 * ids its messages use for the first time, ahead of its messages. The host accepts a selector
 * name only if it is on the allowlist and a class name only if metal-cpp names that class; any
 * other name stays undefined and messages that use it are refused.
 *
 * A batch sent with MTLCPP_BATCH_ASYNC is not waited for. If it fails, the host keeps the error,
 * skips the batches after it, and reports it in the reply to the next batch that is waited for.
 *
 * Blocks (completion handlers and the like) cross as callback ids: the guest keeps the block, the
 * host passes Metal a block of its own that posts an event when called. The guest waits for events
 * with MTLV_OP_MSG_EVENTS on ring 0 (so the wait never holds up ring-1 queries), naming a blob the
 * host writes them into before completing the fence:
 *
 *   wait:    u32 op, u32 len, u32 seq, u32 events blob resource
 *   blob:    u32 seq, u32 count, u32 bytes, u32 pad, then count events
 *   event:   u64 callback id, u32 flags, u32 nargs, then per argument: u32 kind (O or V), u32 8, u64
 *
 * An object argument arrives as a handle: the guest's own handle when it still holds that object,
 * otherwise a new handle the host picked (top bit set), which the guest drops like any other. The
 * block's parameter kinds come from metal-cpp's declarations on both sides, never from the guest.
 */
#ifndef MTLCPP_WIRE_H
#define MTLCPP_WIRE_H

#define MTLV_OP_MSG_BATCH  9u
#define MTLV_OP_MSG_EVENTS 10u

#define MTLCPP_EVENT_FINAL 1u /* the block will not be called again; the guest can release it */
#define MTLCPP_EVENT_COMPLETED 2u /* argument 0 is a command buffer whose status is Completed (final):
                                     the guest answers status from that, as after waitUntilCompleted */

#define MTLCPP_MAX_NAMES 65536u /* name ids are 1 .. MTLCPP_MAX_NAMES - 1 */
#define MTLCPP_MAX_NAME  512u

enum {
    MTLCPP_BATCH_ASYNC = 1u << 0, /* the guest does not wait for this batch's reply */
};

enum {
    MTLCPP_MSG_CLASS    = 1u << 0, /* receiver is the class named by the class id */
    MTLCPP_MSG_FUNCTION = 1u << 1, /* a C function or runtime operation named by the selector id */
};

/* Argument kinds */
enum {
    MTLCPP_ARG_OBJECT   = 'O', /* u64 handle, 0 = nil */
    MTLCPP_ARG_SELECTOR = 'S', /* selector name */
    MTLCPP_ARG_CSTRING  = 'Z', /* bytes including the NUL; the host passes a pointer to its copy */
    MTLCPP_ARG_VALUE    = 'V', /* the argument's bytes as the method signature lays them out */
    MTLCPP_ARG_OUTOBJ   = 'P', /* u64 handle the guest assigned; the host passes an id* and binds the result */
    MTLCPP_ARG_NULL     = 'N', /* a NULL pointer */
    MTLCPP_ARG_BLOCK    = 'K', /* u64 callback id; the host passes a block that posts events for it */
    MTLCPP_ARG_OUTBYTES = 'W', /* the host passes a buffer of the rule's size and returns its bytes */
    MTLCPP_ARG_OBJECTS  = 'A', /* u64 handles (0 = nil): the host passes an array of those objects */
    MTLCPP_ARG_BLOBDATA = 'D', /* u32 blob resource, u64 size: the host passes a dispatch_data_t copy of
                                  the blob's first size bytes (newLibraryWithData:error: only) */
    MTLCPP_ARG_OUTBLOB  = 'X', /* u32 blob resource, u64 size: an output too big for a reply (over
                                  MTLCPP_OUT_INLINE_MAX); the host has Metal write it straight into
                                  that blob of the guest's, which must be its context's */
};

/* The largest byte output a reply carries; bigger ones go through a blob (MTLCPP_ARG_OUTBLOB). */
#define MTLCPP_OUT_INLINE_MAX (3u << 20)

/* Reply kinds */
enum {
    MTLCPP_RET_VOID    = '0',
    MTLCPP_RET_OBJECT  = 'O', /* u32 present (1) or nil (0); bound to the message's result handle */
    MTLCPP_RET_CSTRING = 'Z', /* bytes including the NUL */
    MTLCPP_RET_VALUE   = 'V', /* raw return bytes */
    MTLCPP_RET_CONSTANT = 0x100, /* flag on a value reply, or an object reply that is nil: the getter's
                                    answer is fixed for the receiver's lifetime, so the guest may keep
                                    it (the host decides, by the receiver's protocols) */
};

/* Functions and runtime operations (MTLCPP_MSG_FUNCTION) */
#define MTLCPP_FN_CREATE_DEVICE "MTLCreateSystemDefaultDevice" /* -> object */
#define MTLCPP_FN_COPY_DEVICES  "MTLCopyAllDevices"            /* -> object (NSArray) */
#define MTLCPP_FN_BLOB_BUFFER   "__mtlcpp_bufferForBlob"        /* V u32 res -> object (MTLBuffer over the blob) */
#define MTLCPP_FN_DROP          "__mtlcpp_drop"                /* receiver handle leaves the table */
#define MTLCPP_FN_CONSTANT      "__mtlcpp_constant"            /* Z name -> object (an exported constant on the allowlist) */
#define MTLCPP_FN_BUF_WRITE     "__mtlcpp_bufferWrite"         /* recv MTLBuffer; V u32 blobRes, V u64 dstOff, V u64 len -> void */
#define MTLCPP_FN_BUF_READ      "__mtlcpp_bufferRead"          /* recv MTLBuffer; V u32 blobRes, V u64 srcOff, V u64 len -> void */

/* ---- sizes of pointer arguments ------------------------------------------------------------- */

#include <stdint.h>
#include <string.h>

enum {
    MTLCPP_LEN_ARG = 1,        /* a: the argument holding the byte count */
    MTLCPP_LEN_TEXTURE,        /* a: MTLRegion argument, b: bytesPerRow, c: bytesPerImage (or ~0u) */
    MTLCPP_LEN_DATATYPE,       /* a: the MTLDataType argument */
    MTLCPP_LEN_DATATYPE_RANGE, /* a: the MTLDataType argument, b: the NSRange argument */
    MTLCPP_LEN_COUNT,          /* an array: a: the count argument, b: element size, c: 1 = objects */
    MTLCPP_LEN_RANGE,          /* an array: a: the NSRange argument (its length), b, c: as above */
};

typedef struct {
    const char* selector;
    unsigned    ptr;  /* the pointer argument */
    unsigned    out;  /* 1: the host writes it (MTLCPP_ARG_OUTBYTES); 0: the guest's bytes are read */
    unsigned    rule, a, b, c;
} mtlcpp_mem_rule;

static const mtlcpp_mem_rule mtlcpp_mem_rules[] = {
    {"setBytes:length:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setBytes:length:attributeStride:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setVertexBytes:length:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setVertexBytes:length:attributeStride:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setFragmentBytes:length:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setTileBytes:length:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setMeshBytes:length:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"setObjectBytes:length:atIndex:", 0, 0, MTLCPP_LEN_ARG, 1, 0, 0},
    {"replaceRegion:mipmapLevel:withBytes:bytesPerRow:", 2, 0, MTLCPP_LEN_TEXTURE, 0, 3, ~0u},
    {"replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", 3, 0, MTLCPP_LEN_TEXTURE, 0, 4, 5},
    {"getBytes:bytesPerRow:fromRegion:mipmapLevel:", 0, 1, MTLCPP_LEN_TEXTURE, 2, 1, ~0u},
    {"getBytes:bytesPerRow:bytesPerImage:fromRegion:mipmapLevel:slice:", 0, 1, MTLCPP_LEN_TEXTURE, 3, 1, 2},
    {"setConstantValue:type:atIndex:", 0, 0, MTLCPP_LEN_DATATYPE, 1, 0, 0},
    {"setConstantValue:type:withName:", 0, 0, MTLCPP_LEN_DATATYPE, 1, 0, 0},
    {"setConstantValues:type:withRange:", 0, 0, MTLCPP_LEN_DATATYPE_RANGE, 1, 2, 0},
#include "mtlcpp_arrays.inc" /* generated from metal-cpp: object arrays and the value arrays beside them */
};

/* An array of objects: sent as handles (MTLCPP_ARG_OBJECTS), passed to Metal as an array of ids. */
static inline int mtlcpp_mem_objects(const mtlcpp_mem_rule* r) {
    return (r->rule == MTLCPP_LEN_COUNT || r->rule == MTLCPP_LEN_RANGE) && r->c;
}

static inline const mtlcpp_mem_rule* mtlcpp_mem_rule_for(const char* selector, unsigned ptr) {
    for (unsigned i = 0; i < sizeof mtlcpp_mem_rules / sizeof mtlcpp_mem_rules[0]; i++)
        if (mtlcpp_mem_rules[i].ptr == ptr && !strcmp(mtlcpp_mem_rules[i].selector, selector)) return &mtlcpp_mem_rules[i];
    return 0;
}

/* Bytes per pixel of the uncompressed MTLPixelFormats; 0 for anything else. */
static inline unsigned mtlcpp_pixel_bytes(uint64_t f) {
    if (f == 1 || (f >= 10 && f <= 14) || f == 253) return 1;
    if ((f >= 20 && f <= 25) || (f >= 30 && f <= 34) || (f >= 40 && f <= 43) || f == 250) return 2;
    if (f >= 45 && f <= 48) return 3;
    if ((f >= 53 && f <= 55) || (f >= 60 && f <= 65) || (f >= 70 && f <= 74) || f == 80 || f == 81 ||
        (f >= 90 && f <= 94) || f == 252)
        return 4;
    if (f >= 95 && f <= 99) return 6;
    if ((f >= 103 && f <= 105) || (f >= 110 && f <= 115)) return 8;
    if (f >= 120 && f <= 122) return 12;
    if (f >= 123 && f <= 125) return 16;
    return 0;
}

/* A pixel format's storage block, packed as bytes | width << 8 | height << 16 (width and height in
 * pixels): 1x1 for the uncompressed formats; 4x4 for BC, ETC2 and EAC; 4x4 to 12x12 for ASTC (LDR,
 * sRGB and HDR). 0 for anything else, refused: PVRTC (Metal takes no row stride for it) and
 * formats this does not know. */
static inline uint32_t mtlcpp_format_block(uint64_t f) {
#define MTLCPP_BLOCK(bytes, w, h) ((uint32_t)(bytes) | (uint32_t)(w) << 8 | (uint32_t)(h) << 16)
    static const uint8_t astc[15][2] = {{4, 4}, {5, 4}, {5, 5}, {6, 5}, {6, 6}, {0, 0}, {8, 5}, {8, 6},
                                        {8, 8}, {10, 5}, {10, 6}, {10, 8}, {10, 10}, {12, 10}, {12, 12}};
    const unsigned px = mtlcpp_pixel_bytes(f);
    if (px) return MTLCPP_BLOCK(px, 1, 1);
    if (f == 130 || f == 131 || f == 140 || f == 141) return MTLCPP_BLOCK(8, 4, 4);  /* BC1, BC4 */
    if ((f >= 132 && f <= 135) || f == 142 || f == 143 || (f >= 150 && f <= 153))
        return MTLCPP_BLOCK(16, 4, 4);                                                /* BC2, BC3, BC5, BC6H, BC7 */
    if (f == 170 || f == 172 || (f >= 180 && f <= 183)) return MTLCPP_BLOCK(8, 4, 4); /* EAC R11, ETC2 RGB8 (A1) */
    if (f == 174 || f == 176 || f == 178 || f == 179) return MTLCPP_BLOCK(16, 4, 4); /* EAC RG11, EAC RGBA8 */
    const uint64_t base = f >= 222 ? 222 : f >= 204 ? 204 : 186;                    /* ASTC HDR, LDR, sRGB */
    if (f >= base && f <= base + 14 && astc[f - base][0]) return MTLCPP_BLOCK(16, astc[f - base][0], astc[f - base][1]);
    return 0;
#undef MTLCPP_BLOCK
}

/* Bytes Metal reads for one value of an MTLDataType (3-element vectors as 4); 0 for anything else. */
static inline unsigned mtlcpp_datatype_bytes(uint64_t t) {
    static const struct { uint8_t first, last, elem; } k[] = {
        {3, 6, 4},     /* float .. float4 */
        {16, 19, 2},   /* half */
        {29, 32, 4},   /* int */
        {33, 36, 4},   /* uint */
        {37, 40, 2},   /* short */
        {41, 44, 2},   /* ushort */
        {45, 48, 1},   /* char */
        {49, 52, 1},   /* uchar */
        {53, 56, 1},   /* bool */
        {81, 84, 8},   /* long */
        {85, 88, 8},   /* ulong */
        {121, 124, 2}, /* bfloat */
    };
    for (unsigned i = 0; i < sizeof k / sizeof k[0]; i++)
        if (t >= k[i].first && t <= k[i].last) {
            unsigned n = (unsigned)(t - k[i].first) + 1;
            return k[i].elem * (n == 3 ? 4 : n);
        }
    return 0;
}

/* The size a rule gives, from the call's argument values (vals[i] holds argument i's bytes, lens[i]
 * how many) and, for textures, the receiver's storage block (mtlcpp_format_block). 0 when it cannot
 * be computed or is implausibly large (over 1 GiB): the call is refused. For a compressed format,
 * bytesPerRow is from one row of blocks to the next, as Metal takes it. */
static inline uint64_t mtlcpp_mem_bytes(const mtlcpp_mem_rule* r, const uint8_t* const* vals, const uint32_t* lens, unsigned nargs,
                                        uint32_t block) {
    const uint64_t limit = 1ull << 30;
    uint64_t       v[6] = {0, 0, 0, 0, 0, 0};
#define MTLCPP_ARG_U64(i, out) (((i) < nargs && lens[i] == 8) ? (memcpy(&(out), vals[i], 8), 1) : 0)
    switch (r->rule) {
    case MTLCPP_LEN_ARG: {
        uint64_t n;
        return MTLCPP_ARG_U64(r->a, n) && n <= limit ? n : 0;
    }
    case MTLCPP_LEN_TEXTURE: {
        uint64_t       bpr = 0, bpi = 0;
        const uint64_t bb = block & 0xff, bw = (block >> 8) & 0xff, bh = (block >> 16) & 0xff;
        if (r->a >= nargs || lens[r->a] != 48 || !bb || !bw || !bh || !MTLCPP_ARG_U64(r->b, bpr)) return 0;
        memcpy(v, vals[r->a], 48); /* MTLRegion: origin x, y, z; size width, height, depth */
        const uint64_t w = v[3], h = v[4], d = v[5];
        if (!w || !h || !d || w > (1u << 16) || h > (1u << 16) || d > (1u << 16) || bpr > limit) return 0;
        if (r->c != ~0u) {
            if (!MTLCPP_ARG_U64(r->c, bpi) || bpi > limit) return 0;
        } else {
            if (d != 1) return 0; /* the variants without bytesPerImage are for one image */
            bpi = 0;
        }
        const uint64_t cols = (w + bw - 1) / bw, rows = (h + bh - 1) / bh; /* in blocks */
        if (bpr < cols * bb) return 0;
        const uint64_t n = (d - 1) * bpi + (rows - 1) * bpr + cols * bb;
        return n <= limit ? n : 0;
    }
    case MTLCPP_LEN_DATATYPE: {
        uint64_t t;
        return MTLCPP_ARG_U64(r->a, t) ? mtlcpp_datatype_bytes(t) : 0;
    }
    case MTLCPP_LEN_COUNT: {
        uint64_t n;
        return MTLCPP_ARG_U64(r->a, n) && n <= (1u << 16) ? n * r->b : 0;
    }
    case MTLCPP_LEN_RANGE: {
        uint64_t range[2];
        if (r->a >= nargs || lens[r->a] != 16) return 0;
        memcpy(range, vals[r->a], 16);
        return range[1] <= (1u << 16) ? range[1] * r->b : 0;
    }
    case MTLCPP_LEN_DATATYPE_RANGE: {
        uint64_t t, range[2];
        if (!MTLCPP_ARG_U64(r->a, t) || r->b >= nargs || lens[r->b] != 16) return 0;
        memcpy(range, vals[r->b], 16);
        const uint64_t n = (uint64_t)mtlcpp_datatype_bytes(t) * range[1];
        return range[1] <= (1u << 20) && n <= limit ? n : 0;
    }
    }
#undef MTLCPP_ARG_U64
    return 0;
}

#endif
