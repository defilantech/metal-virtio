//go:build linux

package main

import (
	"testing"
	"unsafe"
)

func TestLinuxDRMUAPIStructSizes(t *testing.T) {
	checks := []struct {
		name string
		got  uintptr
		want uintptr
	}{
		{"drm_gem_close", unsafe.Sizeof(drmGemCloseReq{}), 8},
		{"drm_virtgpu_map", unsafe.Sizeof(drmVirtgpuMapReq{}), 16},
		{"drm_virtgpu_execbuffer", unsafe.Sizeof(drmVirtgpuExecbufferReq{}), 64},
		{"drm_virtgpu_getparam", unsafe.Sizeof(drmVirtgpuGetparamReq{}), 16},
		{"drm_virtgpu_get_caps", unsafe.Sizeof(drmVirtgpuGetCapsReq{}), 24},
		{"drm_virtgpu_resource_create_blob", unsafe.Sizeof(drmVirtgpuResourceCreateBlobReq{}), 48},
		{"drm_virtgpu_context_set_param", unsafe.Sizeof(drmVirtgpuContextSetParam{}), 16},
		{"drm_virtgpu_context_init", unsafe.Sizeof(drmVirtgpuContextInitReq{}), 16},
	}
	for _, tc := range checks {
		if tc.got != tc.want {
			t.Errorf("sizeof(%s) = %d, want %d", tc.name, tc.got, tc.want)
		}
	}
}
