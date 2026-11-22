// Linux shim for Apple's metal-cpp: the Objective-C runtime types and functions its headers use.
// Implemented by poc/mtlcpp/runtime (libmtlcpp), which forwards messages to the host's Metal.
#pragma once

// Apple's objc headers bring in the availability macros; metal-cpp's NSPrivate.hpp checks them
// (for its exported constants) before including anything else that would.
#include <TargetConditionals.h>

// Linux compilers spell the architecture __aarch64__; metal-cpp checks Apple's spelling.
#if defined(__aarch64__) && !defined(__arm64__)
#define __arm64__ 1
#endif

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct objc_class* Class;
struct objc_object {
    Class isa;
};
typedef struct objc_object* id;
typedef const struct objc_selector* SEL;
typedef struct objc_object Protocol;
typedef bool BOOL;
typedef id (*IMP)(id, SEL, ...);

Class       objc_lookUpClass(const char* name);
Protocol*   objc_getProtocol(const char* name);
SEL         sel_registerName(const char* str);
const char* sel_getName(SEL sel);
const char* class_getName(Class cls);

#ifdef __cplusplus
}
#endif
