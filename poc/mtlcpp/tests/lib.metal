// Kernels for tests/metallib.cpp, compiled ahead of time into a .metallib on a Mac with Xcode
// (poc/mtlcpp/make-metallib.sh), the way MLX and llama.cpp ship theirs.
#include <metal_stdlib>
using namespace metal;

kernel void scale2(device float* x [[buffer(0)]], uint i [[thread_position_in_grid]]) { x[i] *= 2.0f; }

kernel void offset(device float* x [[buffer(0)]], constant float& d [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    x[i] += d;
}
