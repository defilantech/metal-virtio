// Milestone 1: every metal-cpp header, unmodified, compiles for Linux arm64 against the shims,
// including the private implementation (class, selector and constant definitions). MetalFX is
// out of scope: it needs Apple's simd library.
#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#define CA_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>
#include <QuartzCore/QuartzCore.hpp>

int main() { return 0; }
