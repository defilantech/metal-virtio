# Build libmetal_virtio (static + shared), pkg-config file, and C11 tests.
# Works on Linux arm64 (with DRM virtio-gpu transport) and macOS (for SDK unit/header tests).

CC       ?= cc
AR       ?= ar
PREFIX   ?= /usr/local
LIBDIR   ?= $(PREFIX)/lib
INCDIR   ?= $(PREFIX)/include
PKGDIR   ?= $(LIBDIR)/pkgconfig
VERSION   = 1.0.0
SOVERSION = 1

OUT      ?= build
UNAME_S  := $(shell uname -s)

CFLAGS   ?= -O2 -g
WARN     := -std=c11 -Wall -Wextra -Werror -Wpedantic
CPPFLAGS := -Iinclude -Isrc
LDFLAGS  ?=
LDLIBS   := -lpthread

ifeq ($(UNAME_S),Darwin)
  SHLIB_NAME := libmetal_virtio.dylib
  SHLIB_LINK := -dynamiclib -install_name $(LIBDIR)/$(SHLIB_NAME)
else
  SHLIB_NAME := libmetal_virtio.so
  SHLIB_LINK := -shared -Wl,-soname,$(SHLIB_NAME).$(SOVERSION)
endif

SRCS     := src/mv_error.c src/mv_wire.c src/mv_virtio.c src/mv_api.c
OBJS     := $(patsubst src/%.c,$(OUT)/%.o,$(SRCS))

STATIC_LIB := $(OUT)/libmetal_virtio.a
SHARED_LIB := $(OUT)/$(SHLIB_NAME)
PC_FILE    := $(OUT)/metal-virtio.pc

TEST_C11   := $(OUT)/test_c11_header
TEST_UNIT  := $(OUT)/test_unit
TEST_CONF  := $(OUT)/test_conformance

.PHONY: all test install clean

all: $(STATIC_LIB) $(SHARED_LIB) $(PC_FILE) $(TEST_C11) $(TEST_UNIT) $(TEST_CONF)

$(OUT):
	mkdir -p $(OUT)

$(OUT)/%.o: src/%.c include/metal_virtio.h src/mv_internal.h | $(OUT)
	$(CC) $(WARN) $(CFLAGS) -fPIC $(CPPFLAGS) -c $< -o $@

$(STATIC_LIB): $(OBJS)
	$(AR) rcs $@ $^

$(SHARED_LIB): $(OBJS)
	$(CC) $(SHLIB_LINK) $(LDFLAGS) -o $@ $^ $(LDLIBS)

$(PC_FILE): metal-virtio.pc.in | $(OUT)
	sed -e 's|@PREFIX@|$(PREFIX)|g' \
	    -e 's|@LIBDIR@|$(LIBDIR)|g' \
	    -e 's|@INCLUDEDIR@|$(INCDIR)|g' \
	    -e 's|@VERSION@|$(VERSION)|g' \
	    $< > $@

$(TEST_C11): tests/test_c11_header.c include/metal_virtio.h $(STATIC_LIB)
	$(CC) -std=c11 -Wall -Wextra -Werror -Wpedantic $(CFLAGS) -Iinclude $< $(STATIC_LIB) $(LDLIBS) -o $@

$(TEST_UNIT): tests/test_unit.c include/metal_virtio.h src/mv_internal.h $(STATIC_LIB)
	$(CC) $(WARN) $(CFLAGS) $(CPPFLAGS) $< $(STATIC_LIB) $(LDLIBS) -o $@

$(TEST_CONF): tests/test_conformance.c include/metal_virtio.h $(STATIC_LIB)
	$(CC) $(WARN) $(CFLAGS) -Iinclude $< $(STATIC_LIB) $(LDLIBS) -o $@

test: all
	$(TEST_C11)
	$(TEST_UNIT)

install: $(STATIC_LIB) $(SHARED_LIB) $(PC_FILE)
	install -d $(DESTDIR)$(INCDIR) $(DESTDIR)$(LIBDIR) $(DESTDIR)$(PKGDIR)
	install -m 0644 include/metal_virtio.h $(DESTDIR)$(INCDIR)/metal_virtio.h
	install -m 0644 $(STATIC_LIB) $(DESTDIR)$(LIBDIR)/libmetal_virtio.a
	install -m 0755 $(SHARED_LIB) $(DESTDIR)$(LIBDIR)/$(SHLIB_NAME)
	install -m 0644 $(PC_FILE) $(DESTDIR)$(PKGDIR)/metal-virtio.pc

clean:
	rm -rf $(OUT)
