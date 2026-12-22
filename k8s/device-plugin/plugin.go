package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"log"
	"strconv"
	"sync"

	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const (
	defaultResourceName     = "metal-virtio.dev/gpu-memory-gib"
	defaultRenderNode       = "/dev/dri/renderD128"
	defaultUnitBytes        = uint64(1) << 30
	defaultMinApertureBytes = uint64(256) << 20
	defaultMaxBlobsPerPod   = uint32(256)
	defaultMaxContextsPod   = uint32(4)
	defaultSocketName       = "metal-virtio-capacity.sock"
)

// Config controls how GPU capacity is partitioned and advertised to kubelet.
type Config struct {
	ResourceName          string
	RenderNode            string
	UnitBytes             uint64
	ReserveBytes          uint64
	OverrideMemoryBytes   uint64
	OverrideApertureBytes uint64
	MinApertureBytes      uint64
	MaxBlobsPerPod        uint32
	MaxContextsPerPod     uint32
	SocketDir             string
	SocketName            string
}

func (c Config) withDefaults() Config {
	if c.ResourceName == "" {
		c.ResourceName = defaultResourceName
	}
	if c.RenderNode == "" {
		c.RenderNode = defaultRenderNode
	}
	if c.UnitBytes == 0 {
		c.UnitBytes = defaultUnitBytes
	}
	if c.MinApertureBytes == 0 {
		c.MinApertureBytes = defaultMinApertureBytes
	}
	if c.MaxBlobsPerPod == 0 {
		c.MaxBlobsPerPod = defaultMaxBlobsPerPod
	}
	if c.MaxContextsPerPod == 0 {
		c.MaxContextsPerPod = defaultMaxContextsPod
	}
	if c.SocketDir == "" {
		c.SocketDir = pluginapi.DevicePluginPath
	}
	if c.SocketName == "" {
		c.SocketName = defaultSocketName
	}
	return c
}

// AllocationPlan is the concrete host-enforced quota computed for a container allocation.
type AllocationPlan struct {
	Units         int
	MemoryBytes   uint64
	ApertureBytes uint64
	MaxBlobs      uint32
	MaxContexts   uint32
}

type activeGrant struct {
	token            [32]byte
	deviceIDs        []string
	maxBytes         uint64
	maxApertureBytes uint64
}

// MetricsSnapshot is a point-in-time view of node capacity and live grant metrics.
type MetricsSnapshot struct {
	DeviceName            string
	RenderNode            string
	ResourceName          string
	WorkingSetBytes       uint64
	UsableMemoryBytes     uint64
	TotalApertureBytes    uint64
	HostPageSize          uint64
	TotalUnits            int
	HostGrantsEnabled     bool
	ActiveGrants          int
	GrantedMemoryBytes    uint64
	GrantedApertureBytes  uint64
	AllocationsTotal      uint64
	AllocationErrorsTotal uint64
}

// Plugin implements kubelet's v1beta1 DevicePluginServer using discrete GPU memory units.
type Plugin struct {
	pluginapi.UnimplementedDevicePluginServer

	cfg           Config
	caps          Caps
	usableMemory  uint64
	totalAperture uint64
	hostPageSize  uint64
	devices       []*pluginapi.Device
	deviceSet     map[string]struct{}

	quotaClient QuotaClient
	randReader  io.Reader
	logger      *log.Logger

	stopCh chan struct{}

	mu                    sync.Mutex
	deviceToGrant         map[string]*activeGrant
	allocationsTotal      uint64
	allocationErrorsTotal uint64
}

// NewPlugin validates cfg against probed device capabilities and builds the advertised unit list.
func NewPlugin(cfg Config, caps Caps, quotaClient QuotaClient, logger *log.Logger) (*Plugin, error) {
	cfg = cfg.withDefaults()
	if logger == nil {
		logger = log.Default()
	}

	totalMem := caps.RecommendedMaxWorkingSetSize
	if cfg.OverrideMemoryBytes > 0 {
		if totalMem > 0 && cfg.OverrideMemoryBytes < totalMem {
			totalMem = cfg.OverrideMemoryBytes
		} else if totalMem == 0 {
			totalMem = cfg.OverrideMemoryBytes
		}
	}
	if totalMem <= cfg.ReserveBytes {
		return nil, fmt.Errorf("usable GPU memory is 0 (detected=%d, reserve=%d)", totalMem, cfg.ReserveBytes)
	}
	usableMem := totalMem - cfg.ReserveBytes

	totalUnits := int(usableMem / cfg.UnitBytes)
	if totalUnits <= 0 {
		return nil, fmt.Errorf("usable GPU memory (%d bytes) is smaller than one unit (%d bytes)", usableMem, cfg.UnitBytes)
	}

	totalAperture := caps.ShmSize
	if cfg.OverrideApertureBytes > 0 && (totalAperture == 0 || cfg.OverrideApertureBytes < totalAperture) {
		totalAperture = cfg.OverrideApertureBytes
	}
	if totalAperture == 0 {
		return nil, fmt.Errorf("GPU shared-memory aperture is 0")
	}

	pageSize := uint64(caps.HostPageSize)
	if pageSize == 0 {
		pageSize = 16384
	}

	devices := make([]*pluginapi.Device, totalUnits)
	deviceSet := make(map[string]struct{}, totalUnits)
	for i := 0; i < totalUnits; i++ {
		id := fmt.Sprintf("gpu-mem-%04d", i)
		devices[i] = &pluginapi.Device{
			ID:     id,
			Health: pluginapi.Healthy,
		}
		deviceSet[id] = struct{}{}
	}

	return &Plugin{
		cfg:           cfg,
		caps:          caps,
		usableMemory:  usableMem,
		totalAperture: totalAperture,
		hostPageSize:  pageSize,
		devices:       devices,
		deviceSet:     deviceSet,
		quotaClient:   quotaClient,
		randReader:    rand.Reader,
		logger:        logger,
		stopCh:        make(chan struct{}),
		deviceToGrant: make(map[string]*activeGrant),
	}, nil
}

// TotalUnits returns the number of advertised capacity units on this node.
func (p *Plugin) TotalUnits() int {
	return len(p.devices)
}

// UsableMemoryBytes returns the schedulable GPU working-set memory after reserve subtraction.
func (p *Plugin) UsableMemoryBytes() uint64 {
	return p.usableMemory
}

// TotalApertureBytes returns the node's GPU shared-memory aperture size.
func (p *Plugin) TotalApertureBytes() uint64 {
	return p.totalAperture
}

// Snapshot returns a thread-safe snapshot of capacity, active grants, and allocation counters.
func (p *Plugin) Snapshot() MetricsSnapshot {
	p.mu.Lock()
	defer p.mu.Unlock()

	seen := make(map[*activeGrant]struct{})
	var grantedMem, grantedAp uint64
	for _, g := range p.deviceToGrant {
		if g == nil {
			continue
		}
		if _, ok := seen[g]; ok {
			continue
		}
		seen[g] = struct{}{}
		grantedMem += g.maxBytes
		grantedAp += g.maxApertureBytes
	}

	return MetricsSnapshot{
		DeviceName:            p.caps.Name,
		RenderNode:            p.cfg.RenderNode,
		ResourceName:          p.cfg.ResourceName,
		WorkingSetBytes:       p.caps.RecommendedMaxWorkingSetSize,
		UsableMemoryBytes:     p.usableMemory,
		TotalApertureBytes:    p.totalAperture,
		HostPageSize:          p.hostPageSize,
		TotalUnits:            len(p.devices),
		HostGrantsEnabled:     p.quotaClient != nil,
		ActiveGrants:          len(seen),
		GrantedMemoryBytes:    grantedMem,
		GrantedApertureBytes:  grantedAp,
		AllocationsTotal:      p.allocationsTotal,
		AllocationErrorsTotal: p.allocationErrorsTotal,
	}
}

// PlanAllocation calculates the memory and proportional aperture quotas for requestedUnits.
func (p *Plugin) PlanAllocation(requestedUnits int) (AllocationPlan, error) {
	totalUnits := len(p.devices)
	if requestedUnits <= 0 || requestedUnits > totalUnits {
		return AllocationPlan{}, fmt.Errorf("invalid unit count %d (node capacity is %d)", requestedUnits, totalUnits)
	}

	memBytes := uint64(requestedUnits) * p.cfg.UnitBytes
	if memBytes > p.usableMemory {
		memBytes = p.usableMemory
	}

	// Divide the shared-memory aperture proportionally across requested units so co-located pods
	// cannot exhaust the VM's BAR window, while keeping a usable floor for staging and KV buffers.
	apBytes := (p.totalAperture / uint64(totalUnits)) * uint64(requestedUnits)
	apRem := ((p.totalAperture % uint64(totalUnits)) * uint64(requestedUnits)) / uint64(totalUnits)
	apBytes += apRem

	minAp := p.cfg.MinApertureBytes
	if minAp > p.totalAperture {
		minAp = p.totalAperture
	}
	if apBytes < minAp {
		apBytes = minAp
	}
	if apBytes > p.totalAperture {
		apBytes = p.totalAperture
	}
	if p.hostPageSize > 0 {
		apBytes = (apBytes / p.hostPageSize) * p.hostPageSize
		if apBytes < p.hostPageSize {
			apBytes = p.hostPageSize
		}
	}

	return AllocationPlan{
		Units:         requestedUnits,
		MemoryBytes:   memBytes,
		ApertureBytes: apBytes,
		MaxBlobs:      p.cfg.MaxBlobsPerPod,
		MaxContexts:   p.cfg.MaxContextsPerPod,
	}, nil
}

// Stop signals ListAndWatch streams to exit.
func (p *Plugin) Stop() {
	select {
	case <-p.stopCh:
	default:
		close(p.stopCh)
	}
}

func (p *Plugin) GetDevicePluginOptions(context.Context, *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{
		PreStartRequired:                false,
		GetPreferredAllocationAvailable: false,
	}, nil
}

func (p *Plugin) ListAndWatch(_ *pluginapi.Empty, stream pluginapi.DevicePlugin_ListAndWatchServer) error {
	if err := stream.Send(&pluginapi.ListAndWatchResponse{Devices: p.devices}); err != nil {
		return err
	}
	select {
	case <-p.stopCh:
		return nil
	case <-stream.Context().Done():
		return stream.Context().Err()
	}
}

func (p *Plugin) GetPreferredAllocation(_ context.Context, req *pluginapi.PreferredAllocationRequest) (*pluginapi.PreferredAllocationResponse, error) {
	resp := &pluginapi.PreferredAllocationResponse{}
	for _, r := range req.ContainerRequests {
		n := int(r.AllocationSize)
		if n > len(r.AvailableDeviceIDs) {
			n = len(r.AvailableDeviceIDs)
		}
		resp.ContainerResponses = append(resp.ContainerResponses, &pluginapi.ContainerPreferredAllocationResponse{
			DeviceIDs: append([]string(nil), r.AvailableDeviceIDs[:n]...),
		})
	}
	return resp, nil
}

func (p *Plugin) PreStartContainer(context.Context, *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

func (p *Plugin) generateToken() ([32]byte, error) {
	var tok [32]byte
	for attempt := 0; attempt < 4; attempt++ {
		if _, err := io.ReadFull(p.randReader, tok[:]); err != nil {
			return tok, fmt.Errorf("generate quota token: %w", err)
		}
		for _, b := range tok {
			if b != 0 {
				return tok, nil
			}
		}
	}
	return tok, fmt.Errorf("random source returned all-zero quota token")
}

// revokeStaleGrantsLocked revokes any prior grants that owned any of deviceIDs.
// Kubelet's device manager guarantees a discrete device ID is only allocated to one running
// container at a time, so seeing a device ID again means the earlier container has exited.
func (p *Plugin) revokeStaleGrantsLocked(deviceIDs []string) {
	seen := make(map[*activeGrant]struct{})
	for _, id := range deviceIDs {
		if g := p.deviceToGrant[id]; g != nil {
			seen[g] = struct{}{}
		}
	}
	for g := range seen {
		for _, id := range g.deviceIDs {
			if p.deviceToGrant[id] == g {
				delete(p.deviceToGrant, id)
			}
		}
		if p.quotaClient != nil {
			if err := p.quotaClient.Revoke(g.token); err != nil {
				p.logger.Printf("warning: revoking stale pod quota grant failed (host may have restarted): %v", err)
			}
		}
	}
}

func (p *Plugin) Allocate(_ context.Context, req *pluginapi.AllocateRequest) (out *pluginapi.AllocateResponse, retErr error) {
	resp := &pluginapi.AllocateResponse{
		ContainerResponses: make([]*pluginapi.ContainerAllocateResponse, 0, len(req.ContainerRequests)),
	}

	p.mu.Lock()
	defer func() {
		if retErr != nil {
			p.allocationErrorsTotal++
		}
		p.mu.Unlock()
	}()

	for _, creq := range req.ContainerRequests {
		if len(creq.DevicesIDs) == 0 {
			return nil, fmt.Errorf("allocate request contained zero device IDs")
		}
		seenIDs := make(map[string]struct{}, len(creq.DevicesIDs))
		for _, id := range creq.DevicesIDs {
			if _, ok := p.deviceSet[id]; !ok {
				return nil, fmt.Errorf("unknown GPU capacity unit ID %q", id)
			}
			if _, dup := seenIDs[id]; dup {
				return nil, fmt.Errorf("duplicate GPU capacity unit ID %q", id)
			}
			seenIDs[id] = struct{}{}
		}

		plan, err := p.PlanAllocation(len(creq.DevicesIDs))
		if err != nil {
			return nil, err
		}

		envs := map[string]string{
			"METAL_VIRTIO_GPU_MEMORY_BYTES": strconv.FormatUint(plan.MemoryBytes, 10),
			"METAL_VIRTIO_APERTURE_BYTES":   strconv.FormatUint(plan.ApertureBytes, 10),
		}

		if p.quotaClient != nil {
			p.revokeStaleGrantsLocked(creq.DevicesIDs)

			tok, err := p.generateToken()
			if err != nil {
				return nil, err
			}
			grant := QuotaGrant{
				Token:            tok,
				MaxBytes:         plan.MemoryBytes,
				MaxApertureBytes: plan.ApertureBytes,
				MaxBlobs:         plan.MaxBlobs,
				MaxContexts:      plan.MaxContexts,
			}
			if err := p.quotaClient.Grant(grant); err != nil {
				return nil, fmt.Errorf("register host pod quota grant (%d units, %d bytes): %w",
					plan.Units, plan.MemoryBytes, err)
			}

			rec := &activeGrant{
				token:            tok,
				deviceIDs:        append([]string(nil), creq.DevicesIDs...),
				maxBytes:         plan.MemoryBytes,
				maxApertureBytes: plan.ApertureBytes,
			}
			for _, id := range rec.deviceIDs {
				p.deviceToGrant[id] = rec
			}
			envs["METAL_VIRTIO_QUOTA_TOKEN"] = hex.EncodeToString(tok[:])
		}

		p.allocationsTotal++
		p.logger.Printf("allocated %d unit(s) (mem=%d MiB, aperture=%d MiB, host-grant=%v)",
			plan.Units, plan.MemoryBytes>>20, plan.ApertureBytes>>20, p.quotaClient != nil)

		resp.ContainerResponses = append(resp.ContainerResponses, &pluginapi.ContainerAllocateResponse{
			Envs: envs,
			Devices: []*pluginapi.DeviceSpec{
				{
					ContainerPath: p.cfg.RenderNode,
					HostPath:      p.cfg.RenderNode,
					Permissions:   "rw",
				},
			},
		})
	}
	return resp, nil
}
