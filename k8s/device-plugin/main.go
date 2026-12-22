package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

func dialUnix(ctx context.Context, socketPath string) (*grpc.ClientConn, error) {
	dialer := func(ctx context.Context, addr string) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, "unix", addr)
	}
	return grpc.DialContext(
		ctx,
		socketPath,
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithContextDialer(dialer),
		grpc.WithBlock(),
	)
}

func registerWithKubelet(ctx context.Context, kubeletSocket, endpoint, resourceName string) error {
	dialCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	conn, err := dialUnix(dialCtx, kubeletSocket)
	if err != nil {
		return fmt.Errorf("dial kubelet %s: %w", kubeletSocket, err)
	}
	defer conn.Close()

	client := pluginapi.NewRegistrationClient(conn)
	_, err = client.Register(dialCtx, &pluginapi.RegisterRequest{
		Version:      pluginapi.Version,
		Endpoint:     endpoint,
		ResourceName: resourceName,
		Options: &pluginapi.DevicePluginOptions{
			PreStartRequired:                false,
			GetPreferredAllocationAvailable: false,
		},
	})
	if err != nil {
		return fmt.Errorf("register resource %s with kubelet: %w", resourceName, err)
	}
	return nil
}

func main() {
	var (
		resourceName   = flag.String("resource-name", defaultResourceName, "Kubernetes extended resource name to advertise")
		renderNode     = flag.String("render-node", defaultRenderNode, "DRM render node path")
		unitMiB        = flag.Uint64("unit-mib", 1024, "GPU memory capacity represented by one advertised unit, in MiB")
		reserveGiB     = flag.Uint64("reserve-gib", 0, "GPU working-set headroom reserved from scheduling, in GiB")
		minApertureMiB = flag.Uint64("min-aperture-mib", 256, "Minimum per-pod shared-memory aperture floor, in MiB")
		overrideMemGiB = flag.Uint64("override-memory-gib", 0, "Optional cap on detected GPU working-set memory, in GiB")
		overrideApGiB  = flag.Uint64("override-aperture-gib", 0, "Optional cap on detected GPU shared-memory aperture, in GiB")
		maxBlobs       = flag.Uint("max-blobs-per-pod", uint(defaultMaxBlobsPerPod), "Per-pod live blob count quota when host grants are enabled")
		maxContexts    = flag.Uint("max-contexts-per-pod", uint(defaultMaxContextsPod), "Per-pod DRM context count quota when host grants are enabled")
		adminKeyFile   = flag.String("admin-key-file", "", "Optional path to 32-byte raw or 64-hex host quota admin key for host-enforced pod grants")
		socketDir      = flag.String("socket-dir", pluginapi.DevicePluginPath, "Directory where kubelet device plugin sockets live")
		socketName     = flag.String("socket-name", defaultSocketName, "Unix socket filename for this plugin")
		metricsAddr    = flag.String("metrics-addr", "", "Optional HTTP listen address for Prometheus /metrics and /healthz (e.g. :9402)")
		probeOnly      = flag.Bool("probe-only", false, "Probe the GPU render node, print detected capacity as JSON, and exit")
	)
	flag.Parse()

	logger := log.New(os.Stderr, "metal-virtio-device-plugin: ", log.LstdFlags)

	caps, err := ProbeCaps(*renderNode)
	if err != nil {
		logger.Fatalf("failed to probe %s: %v", *renderNode, err)
	}

	cfg := Config{
		ResourceName:          *resourceName,
		RenderNode:            *renderNode,
		UnitBytes:             *unitMiB << 20,
		ReserveBytes:          *reserveGiB << 30,
		OverrideMemoryBytes:   *overrideMemGiB << 30,
		OverrideApertureBytes: *overrideApGiB << 30,
		MinApertureBytes:      *minApertureMiB << 20,
		MaxBlobsPerPod:        uint32(*maxBlobs),
		MaxContextsPerPod:     uint32(*maxContexts),
		SocketDir:             *socketDir,
		SocketName:            *socketName,
	}

	var quotaClient QuotaClient
	if !*probeOnly && *adminKeyFile != "" {
		adminKey, err := LoadAdminKey(*adminKeyFile)
		if err != nil {
			logger.Fatalf("failed to load admin key: %v", err)
		}
		quotaClient, err = NewQuotaClient(*renderNode, adminKey)
		if err != nil {
			logger.Fatalf("failed to open host quota grant channel on %s: %v", *renderNode, err)
		}
		defer quotaClient.Close()
		logger.Printf("host-enforced pod quota grants enabled (key=%s, max-blobs=%d, max-ctxs=%d)",
			*adminKeyFile, cfg.MaxBlobsPerPod, cfg.MaxContextsPerPod)
	} else if !*probeOnly {
		logger.Printf("host-enforced pod quota grants disabled (--admin-key-file not set); scheduling capacity only")
	}

	plugin, err := NewPlugin(cfg, caps, quotaClient, logger)
	if err != nil {
		logger.Fatalf("failed to initialize plugin: %v", err)
	}

	if *probeOnly {
		out := map[string]any{
			"gpuName":                caps.Name,
			"renderNode":             cfg.RenderNode,
			"resourceName":           cfg.ResourceName,
			"detectedWorkingSetByte": caps.RecommendedMaxWorkingSetSize,
			"usableMemoryBytes":      plugin.UsableMemoryBytes(),
			"totalApertureBytes":     plugin.TotalApertureBytes(),
			"hostPageSize":           caps.HostPageSize,
			"unitBytes":              cfg.UnitBytes,
			"advertisedUnits":        plugin.TotalUnits(),
		}
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(out); err != nil {
			logger.Fatalf("encode probe output: %v", err)
		}
		return
	}

	socketPath := filepath.Join(cfg.SocketDir, cfg.SocketName)
	kubeletSocket := filepath.Join(cfg.SocketDir, "kubelet.sock")

	if err := os.Remove(socketPath); err != nil && !os.IsNotExist(err) {
		logger.Fatalf("remove stale socket %s: %v", socketPath, err)
	}

	lis, err := net.Listen("unix", socketPath)
	if err != nil {
		logger.Fatalf("listen %s: %v", socketPath, err)
	}
	defer func() {
		_ = lis.Close()
		_ = os.Remove(socketPath)
	}()

	srv := grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(srv, plugin)

	serveErr := make(chan error, 1)
	go func() {
		serveErr <- srv.Serve(lis)
	}()

	ctx, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stopSignals()

	var metricsSrv *http.Server
	if *metricsAddr != "" {
		metricsSrv = &http.Server{
			Addr:              *metricsAddr,
			Handler:           MetricsHandler(plugin),
			ReadHeaderTimeout: 5 * time.Second,
		}
		go func() {
			logger.Printf("serving Prometheus metrics on %s/metrics", *metricsAddr)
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

	// Wait briefly for our local listener before registering with kubelet.
	readyCtx, readyCancel := context.WithTimeout(ctx, 5*time.Second)
	readyConn, err := dialUnix(readyCtx, socketPath)
	readyCancel()
	if err != nil {
		logger.Fatalf("plugin socket %s did not become ready: %v", socketPath, err)
	}
	_ = readyConn.Close()

	if err := registerWithKubelet(ctx, kubeletSocket, cfg.SocketName, cfg.ResourceName); err != nil {
		logger.Fatalf("kubelet registration failed: %v", err)
	}
	logger.Printf("registered %s=%d (%s, usable=%d GiB, aperture=%d GiB) on %s",
		cfg.ResourceName, plugin.TotalUnits(), caps.Name,
		plugin.UsableMemoryBytes()>>30, plugin.TotalApertureBytes()>>30, socketPath)

	// Watch for our plugin socket disappearing (which happens on kubelet restart) so the
	// DaemonSet restarts cleanly and re-registers.
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			logger.Printf("shutting down on signal")
			plugin.Stop()
			srv.GracefulStop()
			return
		case err := <-serveErr:
			logger.Fatalf("gRPC server exited: %v", err)
		case <-ticker.C:
			if _, err := os.Stat(socketPath); os.IsNotExist(err) {
				logger.Printf("plugin socket %s removed (kubelet restart); exiting to re-register", socketPath)
				plugin.Stop()
				srv.GracefulStop()
				return
			}
		}
	}
}
