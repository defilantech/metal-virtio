// Recording backend for the ABI shape tests: the test states what each argument must decode to
// and the backend returns a distinctive result for the caller to check.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "mtlcpp_runtime.h"

static void fill(void* p, size_t n, unsigned seed) {
    auto* b = (unsigned char*)p;
    for (size_t i = 0; i < n; i++) b[i] = (unsigned char)(seed * 37 + i * 11 + 1);
}

struct Harness {
    const char* cls;
    const char* sel;
    const char* ret_kind;
    int         nargs;
    struct Want {
        int            mode;  // 0 bytes, 1 handle, 2 pointer, 3 selector name
        unsigned char  bytes[MTLCPP_MAX_INLINE];
        size_t         size;
        uint64_t       value;
        const char*    name;
    } want[MTLCPP_MAX_ARGS];
    bool          called;
    char          error[256];
    unsigned char ret_bytes[MTLCPP_MAX_INLINE];
    uint64_t      ret_handle;

    void begin(const char* c, const char* s, int n, const char* rk) {
        cls = c;
        sel = s;
        nargs = n;
        ret_kind = rk;
        called = false;
        error[0] = 0;
        memset(want, 0, sizeof want);
        fill(ret_bytes, sizeof ret_bytes, 0xA5 + n);
        ret_handle = 0;
    }
    void arg_bytes(int i, const void* p, size_t n) { want[i].mode = 0; memcpy(want[i].bytes, p, n); want[i].size = n; }
    void arg_handle(int i, uint64_t h) { want[i].mode = 1; want[i].value = h; }
    void arg_pointer(int i, uint64_t p) { want[i].mode = 2; want[i].value = p; }
    void arg_selector(int i, const char* name) { want[i].mode = 3; want[i].name = name; }

    void fail(const char* fmt, const char* a = "", long b = 0) {
        if (!error[0]) snprintf(error, sizeof error, fmt, a, b);
    }

    int check(const mtlcpp_call* c, mtlcpp_val* ret) {
        called = true;
        if (strcmp(c->selector, sel)) fail("selector %s", c->selector);
        if (c->nargs != nargs) fail("nargs %s%ld", "", c->nargs);
        for (int i = 0; i < c->nargs && i < nargs; i++) {
            const mtlcpp_val& v = c->args[i];
            const Want&       w = want[i];
            uint64_t          h = 0;
            switch (w.mode) {
            case 0:
                if (v.size != w.size || memcmp(v.data, w.bytes, w.size)) fail("arg %s%ld bytes differ", "", i);
                break;
            case 1:
                memcpy(&h, v.data, 8);
                if (h != w.value) fail("arg %s%ld handle differs", "", i);
                break;
            case 2:
                if ((uint64_t)v.ptr != w.value) fail("arg %s%ld pointer differs", "", i);
                break;
            case 3:
                if (!v.ptr || strcmp((const char*)v.ptr, w.name)) fail("arg %s%ld selector differs", "", i);
                break;
            }
        }
        memcpy(ret->data, ret_bytes, sizeof ret_bytes);
        if (ret_kind[0] == '@') {
            uint64_t one = 1;
            memcpy(ret->data, &one, 8);
            ret_handle = c->ret_handle;
        }
        if (ret_kind[0] == '*' || ret_kind[0] == '^' || ret_kind[0] == ':') ret->ptr = (const void*)0x6ABC;
        if (ret_kind[0] == 'B') ret->data[0] = 1;
        return 0;
    }

    int finish() {
        if (!called) fail("backend never called");
        return error[0] ? 1 : 0;
    }
    int end_void() { return finish(); }
    int end_bytes(const void* r, size_t n) {
        if (memcmp(r, ret_bytes, n) && !(ret_kind[0] == 'B' && *(const unsigned char*)r == 1)) fail("result bytes differ");
        return finish();
    }
    int end_pointer(const void* r) {
        if ((uint64_t)r != 0x6ABC) fail("result pointer differs");
        return finish();
    }
    int end_object(const void* r, const char* cls_want) {
        if (!r || mtlcpp_handle(r) != ret_handle) fail("result handle differs");
        else if (strcmp(mtlcpp_class_of(r), cls_want)) fail("result class %s", mtlcpp_class_of(r));
        return finish();
    }
};

static Harness H;

static int backend(const mtlcpp_call* c, mtlcpp_val* ret, void*) { return H.check(c, ret); }

static int run_all(int (*const* tests)(), size_t n) {
    mtlcpp_set_backend(backend, nullptr);
    size_t failed = 0;
    for (size_t i = 0; i < n; i++) {
        if (tests[i]()) {
            failed++;
            printf("FAIL t%zu -[%s %s]: %s\n", i, H.cls, H.sel, H.error);
        }
    }
    printf("%zu shape tests, %zu passed, %zu failed\n", n, n - failed, failed);
    return failed ? 1 : 0;
}
