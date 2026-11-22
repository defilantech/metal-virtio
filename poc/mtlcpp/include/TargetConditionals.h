// Linux shim for Apple's metal-cpp. The guest presents the macOS Metal API (the host runs it).
#pragma once
#define TARGET_OS_MAC       1
#define TARGET_OS_OSX       1
#define TARGET_OS_IPHONE    0
#define TARGET_OS_IOS       0
#define TARGET_OS_TV        0
#define TARGET_OS_WATCH     0
#define TARGET_OS_VISION    0
#define TARGET_OS_SIMULATOR 0

// Availability, as the macOS 27 SDK defines it for a native build with the default deployment
// target. metal-cpp checks these: MTL::CopyAllDevices() returns null without them, and its
// exported constants take a dlsym path that finds nothing in the guest.
#define __MAC_26_0                      260000
#define __MAC_27_0                      270000
#define __MAC_OS_X_VERSION_MIN_REQUIRED 270000
