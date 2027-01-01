/*
 * test_c11_header.c - Strict C11 public ABI header compilation and basic API contract check
 */
#include "metal_virtio.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        return 1; \
    } \
} while (0)

int main(void) {
    CHECK(mv_abi_version() == MV_ABI_VERSION);
    CHECK(MV_ABI_VERSION == 1u);
    CHECK(strcmp(mv_status_string(MV_OK), "ok") == 0);
    CHECK(mv_status_string(MV_ERR_INVALID_ARGUMENT)[0] != '\0');
    CHECK(mv_status_string(MV_ERR_OUT_OF_MEMORY)[0] != '\0');

    /* Verify argument validation sets structured status and thread-local error string. */
    mv_clear_error();
    CHECK(mv_last_error()[0] == '\0');

    mv_status st = mv_device_open(NULL, NULL);
    CHECK(st == MV_ERR_INVALID_ARGUMENT);
    CHECK(mv_last_error()[0] != '\0');

    mv_device_caps caps;
    memset(&caps, 0, sizeof caps);
    st = mv_device_get_caps(NULL, &caps);
    CHECK(st == MV_ERR_INVALID_ARGUMENT);

    mv_buffer* buf = NULL;
    st = mv_buffer_new(NULL, 1024, MV_BUFFER_TIER1_SHARED, &buf);
    CHECK(st == MV_ERR_INVALID_ARGUMENT);
    CHECK(buf == NULL);

    mv_library* lib = NULL;
    st = mv_library_new_with_data(NULL, "MTLB", 4, &lib);
    CHECK(st == MV_ERR_INVALID_ARGUMENT);
    CHECK(lib == NULL);

    /* Calling release/close with NULL must be a safe no-op. */
    mv_device_close(NULL);
    mv_buffer_release(NULL);
    mv_library_release(NULL);
    mv_function_release(NULL);
    mv_pipeline_release(NULL);
    mv_command_queue_release(NULL);
    mv_command_buffer_release(NULL);
    mv_compute_encoder_release(NULL);
    mv_blit_encoder_release(NULL);
    mv_shared_event_release(NULL);

    printf("test_c11_header: PASS (MV_ABI_VERSION=%u)\n", mv_abi_version());
    return 0;
}
