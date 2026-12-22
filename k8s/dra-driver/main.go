package main

import (
	"context"
	"encoding/json"
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"google.golang.org/grpc"
	drapb "k8s.io/kubelet/pkg/apis/dra/v1beta1"
	registerapi "k8s.io/kubelet/pkg/apis/pluginregistration/v1"
)

func lookupGroupGID(name string) *uint32 {
	raw, err := os.ReadFile("/etc/group")
	if err != nil {
		return nil
	}
	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Split(line, ":")
		if len(fields) >= 3 && fields[0] == name {
			if gid, err := strconv.ParseUint(fields[2], 10, 32); err == nil {
				v := uint32(gid)
				return &v
			}
		}
	}
	return nil
}

func main() {
	var (
		driverName     = flag.String("driver-name", defaultDriverName, "Kubernetes DRA driver name")
		nodeName       = flag.String("node-name", os.Getenv("NODE_NAME"), "Kubernetes node name (defaults to $NODE_NAME or hostname)")
		renderNode     = flag.String("render-node", defaultRenderNode, "DRM render node path")
		cdiDir         = flag.String("cdi-dir", defaultCDIDir, "Directory where CDI JSON specifications are written")
		pluginDir      = flag.String("plugin-dir", "/var/lib/kubelet/plugins/gpu.metal-virtio.dev", "Directory for the DRA gRPC socket")
		registrarDir   = flag.String("registrar-dir", "/var/lib/kubelet/plugins_registry", "Kubelet plugin registration socket directory")
		reserveGiB     = flag.Uint64("reserve-gib", 0, "GPU working-set headroom reserved from ResourceSlice capacity, in GiB")
		minApertureMiB = flag.Uint64("min-aperture-mib", 256, "Minimum per-claim shared-memory aperture floor, in MiB")
		overrideMemGiB = flag.Uint64("override-memory-gib", 0, "Optional cap on advertised GPU memory, in GiB")
		overrideApGiB  = flag.Uint64("override-aperture-gib", 0, "Optional cap on advertised GPU aperture, in GiB")
		maxBlobs       = flag.Uint("max-blobs-per-pod", uint(defaultMaxBlobsPerPod), "Per-claim live blob quota when host grants are enabled")
		maxContexts    = flag.Uint("max-contexts-per-pod", uint(defaultMaxContextsPod), "Per-claim DRM context quota when host grants are enabled")
		adminKeyFile   = flag.String("admin-key-file", "", "Optional path to 32-byte raw or 64-hex host quota admin key")
		renderGIDFlag  = flag.Int("render-gid", -1, "Optional GID added to CDI containerEdits.additionalGids (-1 auto-detects 'render' group)")
		metricsAddr    = flag.String("metrics-addr", ":9403", "HTTP listen address for Prometheus /metrics and /healthz (empty to disable)")
		printSlice     = flag.Bool("print-resource-slice", false, "Probe the GPU, print the generated ResourceSlice JSON, and exit")
	)
	flag.Parse()

	logger := log.New(os.Stderr, "metal-virtio-dra-driver: ", log.LstdFlags)

	if *nodeName == "" {
		if h, err := os.Hostname(); err == nil {
			*nodeName = h
		}
	}

	caps, err := ProbeCaps(*renderNode)
	if err != nil {
		logger.Fatalf("failed to probe %s: %v", *renderNode, err)
	}

	var renderGID *uint32
	if *renderGIDFlag >= 0 {
		v := uint32(*renderGIDFlag)
		renderGID = &v
	} else {
		renderGID = lookupGroupGID("render")
	}

	draSocket := filepath.Join(*pluginDir, "dra.sock")
	regSocket := filepath.Join(*registrarDir, *driverName+"-reg.sock")

	cfg := Config{
		DriverName:            *driverName,
		NodeName:              *nodeName,
		RenderNode:            *renderNode,
		CDIDir:                *cdiDir,
		Endpoint:              draSocket,
		ReserveBytes:          *reserveGiB << 30,
		OverrideMemoryBytes:   *overrideMemGiB << 30,
		OverrideApertureBytes: *overrideApGiB << 30,
		MinApertureBytes:      *minApertureMiB << 20,
		MaxBlobsPerPod:        uint32(*maxBlobs),
		MaxContextsPerPod:     uint32(*maxContexts),
		RenderGID:             renderGID,
	}

	if *printSlice {
		drv, err := NewDriver(cfg, caps, nil, nil, logger)
		if err != nil {
			logger.Fatalf("initialize driver: %v", err)
		}
		slice := BuildResourceSlice(*nodeName, *driverName, caps, drv.UsableMemoryBytes(), drv.TotalApertureBytes())
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(slice); err != nil {
			logger.Fatalf("encode ResourceSlice: %v", err)
		}
		return
	}

	k8sClient, err := NewInClusterK8sClient()
	if err != nil {
		logger.Fatalf("initialize Kubernetes client: %v", err)
	}

	var quotaClient QuotaClient
	if *adminKeyFile != "" {
		adminKey, err := LoadAdminKey(*adminKeyFile)
		if err != nil {
			logger.Fatalf("load admin key: %v", err)
		}
		quotaClient, err = NewQuotaClient(*renderNode, adminKey)
		if err != nil {
			logger.Fatalf("open host quota grant channel on %s: %v", *renderNode, err)
		}
		defer quotaClient.Close()
		logger.Printf("host-enforced DRA pod quota grants enabled (key=%s, max-blobs=%d, max-ctxs=%d)",
			*adminKeyFile, cfg.MaxBlobsPerPod, cfg.MaxContextsPerPod)
	} else {
		logger.Printf("host-enforced DRA pod quota grants disabled (--admin-key-file not set)")
	}

	drv, err := NewDriver(cfg, caps, k8sClient, quotaClient, logger)
	if err != nil {
		logger.Fatalf("initialize DRA driver: %v", err)
	}

	ctx, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stopSignals()

	slice := BuildResourceSlice(*nodeName, *driverName, caps, drv.UsableMemoryBytes(), drv.TotalApertureBytes())
	if err := k8sClient.PublishResourceSlice(ctx, slice); err != nil {
		logger.Fatalf("publish ResourceSlice: %v", err)
	}
	sliceName := slice["metadata"].(map[string]any)["name"].(string)
	logger.Printf("published ResourceSlice %s (device=%s, memory=%d MiB, aperture=%d MiB)",
		sliceName, caps.Name, drv.UsableMemoryBytes()>>20, drv.TotalApertureBytes()>>20)
	defer func() {
		delCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = k8sClient.DeleteResourceSlice(delCtx, sliceName)
	}()

	if err := os.MkdirAll(*pluginDir, 0o755); err != nil {
		logger.Fatalf("create plugin dir %s: %v", *pluginDir, err)
	}
	if err := os.MkdirAll(*registrarDir, 0o755); err != nil {
		logger.Fatalf("create registrar dir %s: %v", *registrarDir, err)
	}
	_ = os.Remove(draSocket)
	_ = os.Remove(regSocket)

	draLis, err := net.Listen("unix", draSocket)
	if err != nil {
		logger.Fatalf("listen DRA socket %s: %v", draSocket, err)
	}
	defer func() {
		_ = draLis.Close()
		_ = os.Remove(draSocket)
	}()

	regLis, err := net.Listen("unix", regSocket)
	if err != nil {
		logger.Fatalf("listen registrar socket %s: %v", regSocket, err)
	}
	defer func() {
		_ = regLis.Close()
		_ = os.Remove(regSocket)
	}()

	draSrv := grpc.NewServer()
	drapb.RegisterDRAPluginServer(draSrv, drv)

	regSrv := grpc.NewServer()
	registerapi.RegisterRegistrationServer(regSrv, drv)

	errCh := make(chan error, 2)
	go func() { errCh <- draSrv.Serve(draLis) }()
	go func() { errCh <- regSrv.Serve(regLis) }()

	if *metricsAddr != "" {
		metricsSrv := &http.Server{
			Addr:              *metricsAddr,
			Handler:           MetricsHandler(drv),
			ReadHeaderTimeout: 5 * time.Second,
		}
		go func() {
			logger.Printf("serving DRA Prometheus metrics on %s/metrics", *metricsAddr)
			if err := metricsSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
				logger.Printf("metrics server stopped: %v", err)
			}
		}()
		defer func() {
			shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_ = metricsSrv.Shutdown(shutCtx)
		}()
	}

	logger.Printf("metal-virtio DRA driver ready (dra=%s, reg=%s, cdi=%s)", draSocket, regSocket, *cdiDir)

	select {
	case <-ctx.Done():
		logger.Printf("shutting down on signal")
		regSrv.GracefulStop()
		draSrv.GracefulStop()
	case err := <-errCh:
		logger.Fatalf("gRPC server exited: %v", err)
	}
}
