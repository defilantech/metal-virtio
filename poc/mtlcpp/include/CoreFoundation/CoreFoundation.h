// Linux shim for Apple's metal-cpp: the CoreFoundation types its headers name.
#pragma once
#include <math.h>  // Apple's CoreFoundation.h brings in math.h; MTLAccelerationStructureTypes.hpp relies on it
#include <stdbool.h>
#include <stdint.h>
typedef double                  CFTimeInterval;
typedef const void*             CFTypeRef;
typedef long                    CFIndex;
typedef unsigned char           Boolean;
typedef const struct __CFString* CFStringRef;
typedef struct {
    CFIndex location;
    CFIndex length;
} CFRange;
