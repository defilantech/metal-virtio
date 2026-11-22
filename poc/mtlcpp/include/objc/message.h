// Linux shim for Apple's metal-cpp. As in Apple's runtime, these have no prototype: callers cast
// them to the exact function type of the message they send.
#pragma once
#include <objc/runtime.h>

#ifdef __cplusplus
extern "C" {
#endif
void objc_msgSend(void);
void objc_msgSend_stret(void);
void objc_msgSend_fpret(void);
#ifdef __cplusplus
}
#endif
