// Linux shim for Apple's metal-cpp: libdispatch types its headers name (passed as opaque pointers).
#pragma once
typedef struct dispatch_queue_s* dispatch_queue_t;
typedef struct dispatch_data_s*  dispatch_data_t;
