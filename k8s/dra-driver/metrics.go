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

// MetricsHandler exposes Prometheus metrics at /metrics and a liveness probe at /healthz.
func MetricsHandler(d *Driver) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, _ *http.Request) {
		s := d.Snapshot()
		w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")

		hostGrants := 0
		if s.HostGrantsEnabled {
			hostGrants = 1
		}

		fmt.Fprintf(w, "# HELP metal_virtio_dra_gpu_info Static metadata about the DRA-exposed Apple Silicon Metal virtio-gpu device.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_gpu_info gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_gpu_info{driver=\"%s\",node=\"%s\",device_name=\"%s\",render_node=\"%s\"} 1\n",
			escapePromLabel(s.DriverName), escapePromLabel(s.NodeName), escapePromLabel(s.DeviceName), escapePromLabel(s.RenderNode))

		fmt.Fprintf(w, "# HELP metal_virtio_dra_usable_memory_bytes Schedulable GPU memory in bytes advertised in ResourceSlice.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_usable_memory_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_usable_memory_bytes %d\n", s.UsableMemoryBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_aperture_bytes Host-visible shared-memory aperture in bytes advertised in ResourceSlice.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_aperture_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_aperture_bytes %d\n", s.TotalApertureBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_host_grants_enabled Whether host-enforced pod quota grants are active (1 or 0).\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_host_grants_enabled gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_host_grants_enabled %d\n", hostGrants)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_prepared_claims Number of currently prepared ResourceClaims on this node.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_prepared_claims gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_prepared_claims %d\n", s.PreparedClaims)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_granted_memory_bytes Sum of host-enforced memory quotas across prepared ResourceClaims.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_granted_memory_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_granted_memory_bytes %d\n", s.GrantedMemoryBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_granted_aperture_bytes Sum of host-enforced aperture quotas across prepared ResourceClaims.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_granted_aperture_bytes gauge\n")
		fmt.Fprintf(w, "metal_virtio_dra_granted_aperture_bytes %d\n", s.GrantedApertureBytes)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_prepare_total Total successful NodePrepareResources claim operations.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_prepare_total counter\n")
		fmt.Fprintf(w, "metal_virtio_dra_prepare_total %d\n", s.PrepareSuccessTotal)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_prepare_errors_total Total failed NodePrepareResources claim operations.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_prepare_errors_total counter\n")
		fmt.Fprintf(w, "metal_virtio_dra_prepare_errors_total %d\n", s.PrepareErrorsTotal)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_unprepare_total Total successful NodeUnprepareResources claim operations.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_unprepare_total counter\n")
		fmt.Fprintf(w, "metal_virtio_dra_unprepare_total %d\n", s.UnprepareSuccessTotal)

		fmt.Fprintf(w, "# HELP metal_virtio_dra_unprepare_errors_total Total failed NodeUnprepareResources claim operations.\n")
		fmt.Fprintf(w, "# TYPE metal_virtio_dra_unprepare_errors_total counter\n")
		fmt.Fprintf(w, "metal_virtio_dra_unprepare_errors_total %d\n", s.UnprepareErrorsTotal)
	})
	return mux
}
