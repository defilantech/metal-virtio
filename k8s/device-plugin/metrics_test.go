package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

func TestMetricsHandlerTracksCapacityGrantsAndErrors(t *testing.T) {
	caps := Caps{
		Name:                         "Apple M5 Max",
		ShmSize:                      16 << 30,
		HostPageSize:                 16384,
		RecommendedMaxWorkingSetSize: 96 << 30,
	}
	qc := &mockQuotaClient{}
	p, err := NewPlugin(Config{ReserveBytes: 4 << 30}, caps, qc, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}

	h := MetricsHandler(p)

	// Health check returns 200 ok.
	hreq := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	hrec := httptest.NewRecorder()
	h.ServeHTTP(hrec, hreq)
	if hrec.Code != http.StatusOK || strings.TrimSpace(hrec.Body.String()) != "ok" {
		t.Fatalf("/healthz = %d %q", hrec.Code, hrec.Body.String())
	}

	// Allocate 4 units, then trigger 1 error with an unknown unit ID.
	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-0000", "gpu-mem-0001", "gpu-mem-0002", "gpu-mem-0003"}},
		},
	}); err != nil {
		t.Fatalf("Allocate: %v", err)
	}
	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-9999"}},
		},
	}); err == nil {
		t.Fatalf("expected unknown device ID error")
	}

	mreq := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	mrec := httptest.NewRecorder()
	h.ServeHTTP(mrec, mreq)
	if mrec.Code != http.StatusOK {
		t.Fatalf("/metrics status = %d", mrec.Code)
	}
	body := mrec.Body.String()
	for _, want := range []string{
		`metal_virtio_gpu_info{device_name="Apple M5 Max",render_node="/dev/dri/renderD128",resource_name="metal-virtio.dev/gpu-memory-gib"} 1`,
		"metal_virtio_gpu_units_total 92",
		"metal_virtio_gpu_host_grants_enabled 1",
		"metal_virtio_gpu_grants_active 1",
		"metal_virtio_gpu_granted_memory_bytes 4294967296",
		"metal_virtio_gpu_allocations_total 1",
		"metal_virtio_gpu_allocation_errors_total 1",
	} {
		if !strings.Contains(body, want) {
			t.Errorf("expected metric line %q in output:\n%s", want, body)
		}
	}
}
