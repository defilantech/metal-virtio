// Kernels and sizes shared by tests/bench.cpp (metal-cpp) and tests/bench_mtlv.cpp (mtlv).
#pragma once

static const unsigned kSmallFloats = 4096;
static const unsigned long kBandwidthBytes = 256ul << 20;

static const char* kBenchSource = R"(
#include <metal_stdlib>
using namespace metal;

kernel void tiny(device float* x [[buffer(0)]], constant uint& n [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i < n) x[i] += 1.0f;
}

kernel void copy4(device const float4* a [[buffer(0)]], device float4* b [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    b[i] = a[i];
}
)";
