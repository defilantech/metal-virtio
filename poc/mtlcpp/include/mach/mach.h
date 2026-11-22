// Linux shim for Apple's metal-cpp: the Mach types its headers name.
#pragma once
typedef int          kern_return_t;
typedef unsigned int mach_port_t;
typedef mach_port_t  task_id_token_t;
