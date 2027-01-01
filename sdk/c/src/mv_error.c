/*
 * mv_error.c - Thread-local diagnostic string and structured error mapping
 */
#define _POSIX_C_SOURCE 200809L

#include "mv_internal.h"

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#define MV_ERROR_BUF_SIZE 512

static _Thread_local char g_last_error[MV_ERROR_BUF_SIZE];

uint32_t mv_abi_version(void) {
    return MV_ABI_VERSION;
}

const char* mv_status_string(mv_status status) {
    switch (status) {
        case MV_OK:                   return "ok";
        case MV_ERR_INVALID_ARGUMENT: return "invalid argument";
        case MV_ERR_NO_DEVICE:        return "no metal-virtio device available";
        case MV_ERR_UNSUPPORTED:      return "operation unsupported on this platform";
        case MV_ERR_OUT_OF_MEMORY:    return "out of memory";
        case MV_ERR_IO:               return "device I/O error";
        case MV_ERR_PROTOCOL:         return "wire protocol error";
        case MV_ERR_COMPILE:          return "shader or metallib error";
        case MV_ERR_NOT_FOUND:        return "object or function not found";
        case MV_ERR_TIMEOUT:          return "operation timed out";
        case MV_ERR_EXECUTION:        return "GPU command execution failed";
        case MV_ERR_QUOTA:            return "GPU quota or access denied";
        case MV_ERR_INTERNAL:         return "internal library error";
        default:                      return "unknown error";
    }
}

const char* mv_last_error(void) {
    return g_last_error;
}

void mv_clear_error(void) {
    g_last_error[0] = '\0';
}

void mv_set_error(mv_status code, const char* fmt, ...) {
    if (!fmt || !fmt[0]) {
        const char* fallback = mv_status_string(code);
        snprintf(g_last_error, sizeof g_last_error, "%s", fallback);
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(g_last_error, sizeof g_last_error, fmt, ap);
    va_end(ap);
    g_last_error[sizeof(g_last_error) - 1] = '\0';
}

mv_status mv_status_from_errno(int errnum) {
    if (errnum == 0) return MV_OK;
    if (errnum < 0) errnum = -errnum;
    switch (errnum) {
        case EINVAL:
        case EDOM:
        case ERANGE:
            return MV_ERR_INVALID_ARGUMENT;
        case ENOENT:
        case ENODEV:
        case ENXIO:
            return MV_ERR_NO_DEVICE;
        case ENOSYS:
        case EOPNOTSUPP:
            return MV_ERR_UNSUPPORTED;
        case ENOMEM:
        case ENOSPC:
            return MV_ERR_OUT_OF_MEMORY;
        case ETIMEDOUT:
            return MV_ERR_TIMEOUT;
        case EACCES:
        case EPERM:
            return MV_ERR_QUOTA;
        case EPROTO:
        case EBADMSG:
            return MV_ERR_PROTOCOL;
        default:
            return MV_ERR_IO;
    }
}
