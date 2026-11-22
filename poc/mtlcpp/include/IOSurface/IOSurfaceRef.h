// Linux shim for Apple's metal-cpp. There is no IOSurface in the guest; the type stays opaque.
#pragma once
typedef struct __IOSurface* IOSurfaceRef;
