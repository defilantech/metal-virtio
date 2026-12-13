# metal-cpp guest runtime and tests. Linux arm64 with clang and libblocksruntime-dev.
#   make            build the runtime library and tests
#   make test       milestone 1 (headers compile and link) and the ABI shape tests
CXX       = clang++
CC        = clang
# STDLIB=-stdlib=libc++ OUT=out-libcxx builds the runtime for programs on libc++ (MLX, as on macOS).
STDLIB    =
FLAGS     = -fPIC -fblocks -g -O2 -Iinclude -Imetal-cpp -Iruntime -Wall -Wno-unused-function $(STDLIB)
CXXFLAGS  = -std=c++17 $(FLAGS)
LDLIBS    = -lBlocksRuntime -ldl -lpthread
OUT       = out

all: $(OUT)/libmtlcpp.a $(OUT)/compile_all $(OUT)/abi_shapes $(OUT)/compute $(OUT)/conformance $(OUT)/metallib $(OUT)/escape $(OUT)/handlers $(OUT)/threads $(OUT)/crash $(OUT)/metal4 $(OUT)/textures $(OUT)/forge $(OUT)/bench $(OUT)/bench_mtlv

$(OUT):
	mkdir -p $(OUT)

$(OUT)/runtime.o: runtime/runtime.cpp runtime/mtlcpp_runtime.h runtime/mtlcpp_sigs.h | $(OUT)
	$(CXX) $(CXXFLAGS) -c -o $@ $<

$(OUT)/msgsend.o: runtime/msgsend_aarch64.S | $(OUT)
	$(CC) -fPIC -c -o $@ $<

$(OUT)/transport.o: runtime/transport_virtio.cpp runtime/mtlcpp_runtime.h runtime/mtlcpp_wire.h | $(OUT)
	$(CXX) $(CXXFLAGS) -c -o $@ $<

$(OUT)/objc_c_api.o: runtime/objc_c_api.cpp runtime/mtlcpp_runtime.h | $(OUT)
	$(CXX) $(CXXFLAGS) -c -o $@ $<

$(OUT)/libmtlcpp.a: $(OUT)/runtime.o $(OUT)/msgsend.o $(OUT)/transport.o $(OUT)/objc_c_api.o
	ar rcs $@ $^

$(OUT)/compile_all: tests/compile_all.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/abi_shapes: tests/abi_shapes.cpp tests/abi_harness.h $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

# The same program builds natively on macOS against Apple's runtime:
#   clang++ -std=c++17 -Imetal-cpp tests/compute.cpp -framework Metal -framework Foundation -o compute
$(OUT)/compute: tests/compute.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/conformance: tests/conformance.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/metallib: tests/metallib.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/textures: tests/textures.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/forge: tests/forge.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/metal4: tests/metal4.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/crash: tests/crash.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/threads: tests/threads.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/handlers: tests/handlers.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/escape: tests/escape.cpp $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

# Performance: the same program natively (clang++ -std=c++17 -O2 -Imetal-cpp tests/bench.cpp
# -framework Metal -framework Foundation) and in the guest, plus the same workloads through mtlv.
$(OUT)/bench: tests/bench.cpp tests/bench_kernels.h $(OUT)/libmtlcpp.a
	$(CXX) $(CXXFLAGS) -o $@ $< $(OUT)/libmtlcpp.a $(LDLIBS)

$(OUT)/bench_mtlv: tests/bench_mtlv.cpp tests/bench_kernels.h ../mtlv/mtlv.cpp ../mtlv/mtlv.h
	$(CXX) -std=c++17 -O2 -o $@ tests/bench_mtlv.cpp ../mtlv/mtlv.cpp -lpthread

test: all
	$(OUT)/compile_all && echo "compile_all: headers compile, link and run"
	$(OUT)/abi_shapes

clean:
	rm -rf $(OUT)

.PHONY: all test clean
