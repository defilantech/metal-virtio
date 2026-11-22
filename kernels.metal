#include <metal_stdlib>
using namespace metal;

kernel void vadd(device const float *a [[buffer(0)]],
                 device const float *b [[buffer(1)]],
                 device float *c       [[buffer(2)]],
                 uint i [[thread_position_in_grid]]) {
    c[i] = a[i] + b[i];
}

kernel void inc(device uint *a [[buffer(0)]],
                uint i [[thread_position_in_grid]]) {
    a[i] += 1u;
}

kernel void copy4(device const float4 *src [[buffer(0)]],
                  device float4 *dst       [[buffer(1)]],
                  uint i [[thread_position_in_grid]]) {
    dst[i] = src[i];
}

kernel void noop(device uint *a [[buffer(0)]],
                 uint i [[thread_position_in_grid]]) {
    if (i == 0xffffffffu) { a[0] = 0u; }
}
