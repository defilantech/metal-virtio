package main

import (
	"fmt"
	"net/http"
	"strings"
)

func escapePromLabel(s string) string {
	r := strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`)
	return r.Replace(s)
}

// MetricsHandler exposes Prometheus text-format metrics at /metrics and a health probe at /healthz.
func MetricsHandler(p *Plugin) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, _ *http.Request) {
		s := p.Snapshot()
		w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")

		hostGrants := 0
		if s.HostGrantsEnabled {
			hostGrants = 1
		}

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_info Static metadata about the exposed Apple Silicon Metal virtio-gpu device.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_info gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_info{device_name=\"%s\",render_node=\"%s\",resource_name=\"%s\"} 1\n",
			escapePromLabel(s.DeviceName), escapePromLabel(s.RenderNode), escapePromLabel(s.ResourceName))

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_working_set_bytes Detected Metal recommended working-set size in bytes.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_working_set_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_working_set_bytes %d\n", s.WorkingSetBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_usable_memory_bytes Schedulable GPU memory in bytes after reserve headroom.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_usable_memory_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_usable_memory_bytes %d\n", s.UsableMemoryBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_aperture_bytes Host-visible shared-memory PCI BAR aperture in bytes.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_aperture_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_aperture_bytes %d\n", s.TotalApertureBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_host_page_size_bytes Host page size in bytes.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_host_page_size_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_host_page_size_bytes %d\n", s.HostPageSize)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_units_total Total discrete capacity units advertised to kubelet.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_units_total gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_units_total %d\n", s.TotalUnits)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_host_grants_enabled Whether host-enforced pod quota grants are active (1 or 0).\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_host_grants_enabled gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_host_grants_enabled %d\n", hostGrants)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_grants_active Number of active host pod quota grants tracked by the plugin.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_grants_active gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_grants_active %d\n", s.ActiveGrants)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_granted_memory_bytes Sum of host-enforced memory quotas across active pod grants.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_granted_memory_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_granted_memory_bytes %d\n", s.GrantedMemoryBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_granted_aperture_bytes Sum of host-enforced aperture quotas across active pod grants.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_granted_aperture_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_gpu_granted_aperture_bytes %d\n", s.GrantedApertureBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_allocations_total Total successful kubelet container allocations served.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_allocations_total counter\n")
		fmt.Fprintf(w, "metal_virtio_gpu_allocations_total %d\n", s.AllocationsTotal)

		fmt.Fprintf(w, "# HELP metal_virtio_gpu_allocation_errors_total Total failed kubelet Allocate RPCs.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_gpu_allocation_errors_total counter\n")
		fmt.Fprintf(w, "metal_virtio_gpu_allocation_errors_total %d\n", s.AllocationErrorsTotal)
	})
	return mux
}
