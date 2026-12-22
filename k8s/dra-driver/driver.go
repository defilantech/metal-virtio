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

	drapb "k8s.io/kubelet/pkg/apis/dra/v1beta1"
	registerapi "k8s.io/kubelet/pkg/apis/pluginregistration/v1"
)

const (
	defaultDriverName         = "gpu.metal-virtio.dev"
	defaultDeviceName         = "metal-gpu-0"
	defaultRenderNode         = "/dev/dri/renderD128"
	defaultCDIDir             = "/var/run/cdi"
	defaultMaxBlobsPerPod     = uint32(256)
	defaultMaxContextsPod     = uint32(4)
	defaultClaimMemBytes      = uint64(4) << 30
	defaultClaimApertureBytes = uint64(1) << 30
	defaultMinApertureBytes   = uint64(256) << 20
)

// Config configures the Kubernetes DRA kubelet node plugin for metal-virtio.
type Config struct {
	DriverName            string
	NodeName              string
	RenderNode            string
	CDIDir                string
	Endpoint              string
	ReserveBytes          uint64
	OverrideMemoryBytes   uint64
	OverrideApertureBytes uint64
	MinApertureBytes      uint64
	MaxBlobsPerPod        uint32
	MaxContextsPerPod     uint32
	RenderGID             *uint32
}

func (c Config) withDefaults() Config {
	if c.DriverName == "" {
		c.DriverName = defaultDriverName
	}
	if c.RenderNode == "" {
		c.RenderNode = defaultRenderNode
	}
	if c.CDIDir == "" {
		c.CDIDir = defaultCDIDir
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
	return c
}

type preparedClaim struct {
	claimUID      string
	requestNames  []string
	poolName      string
	deviceName    string
	cdiDeviceID   string
	token         [32]byte
	hasHostGrant  bool
	memoryBytes   uint64
	apertureBytes uint64
}

// DRAMetricsSnapshot is a point-in-time view of DRA node capacity and live prepared claims.
type DRAMetricsSnapshot struct {
	DriverName            string
	NodeName              string
	DeviceName            string
	RenderNode            string
	WorkingSetBytes       uint64
	UsableMemoryBytes     uint64
	TotalApertureBytes    uint64
	HostPageSize          uint64
	HostGrantsEnabled     bool
	PreparedClaims        int
	GrantedMemoryBytes    uint64
	GrantedApertureBytes  uint64
	PrepareSuccessTotal   uint64
	PrepareErrorsTotal    uint64
	UnprepareSuccessTotal uint64
	UnprepareErrorsTotal  uint64
}

// Driver implements kubelet's DRAPluginServer and pluginregistration RegistrationServer.
type Driver struct {
	drapb.UnimplementedDRAPluginServer
	registerapi.UnimplementedRegistrationServer

	cfg           Config
	caps          Caps
	usableMemory  uint64
	totalAperture uint64
	hostPageSize  uint64

	claimFetcher ClaimFetcher
	quotaClient  QuotaClient
	randReader   io.Reader
	logger       *log.Logger

	mu                    sync.Mutex
	claims                map[string]*preparedClaim
	prepareSuccessTotal   uint64
	prepareErrorsTotal    uint64
	unprepareSuccessTotal uint64
	unprepareErrorsTotal  uint64
}

// NewDriver validates cfg against probed GPU capabilities and builds the DRA driver server.
func NewDriver(cfg Config, caps Caps, claimFetcher ClaimFetcher, quotaClient QuotaClient, logger *log.Logger) (*Driver, error) {
	cfg = cfg.withDefaults()
	if logger == nil {
		logger = log.Default()
	}

	totalMem := caps.RecommendedMaxWorkingSetSize
	if cfg.OverrideMemoryBytes > 0 {
		if totalMem == 0 || cfg.OverrideMemoryBytes < totalMem {
			totalMem = cfg.OverrideMemoryBytes
		}
	}
	if totalMem <= cfg.ReserveBytes {
		return nil, fmt.Errorf("usable GPU memory is 0 (detected=%d, reserve=%d)", totalMem, cfg.ReserveBytes)
	}
	usableMem := totalMem - cfg.ReserveBytes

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

	return &Driver{
		cfg:           cfg,
		caps:          caps,
		usableMemory:  usableMem,
		totalAperture: totalAperture,
		hostPageSize:  pageSize,
		claimFetcher:  claimFetcher,
		quotaClient:   quotaClient,
		randReader:    rand.Reader,
		logger:        logger,
		claims:        make(map[string]*preparedClaim),
	}, nil
}

// UsableMemoryBytes returns the node's schedulable GPU memory after reserve headroom.
func (d *Driver) UsableMemoryBytes() uint64 { return d.usableMemory }

// TotalApertureBytes returns the node's usable GPU shared-memory PCI BAR aperture.
func (d *Driver) TotalApertureBytes() uint64 { return d.totalAperture }

// Snapshot returns a thread-safe metrics snapshot.
func (d *Driver) Snapshot() DRAMetricsSnapshot {
	d.mu.Lock()
	defer d.mu.Unlock()

	var mem, ap uint64
	for _, c := range d.claims {
		mem += c.memoryBytes
		ap += c.apertureBytes
	}
	return DRAMetricsSnapshot{
		DriverName:            d.cfg.DriverName,
		NodeName:              d.cfg.NodeName,
		DeviceName:            d.caps.Name,
		RenderNode:            d.cfg.RenderNode,
		WorkingSetBytes:       d.caps.RecommendedMaxWorkingSetSize,
		UsableMemoryBytes:     d.usableMemory,
		TotalApertureBytes:    d.totalAperture,
		HostPageSize:          d.hostPageSize,
		HostGrantsEnabled:     d.quotaClient != nil,
		PreparedClaims:        len(d.claims),
		GrantedMemoryBytes:    mem,
		GrantedApertureBytes:  ap,
		PrepareSuccessTotal:   d.prepareSuccessTotal,
		PrepareErrorsTotal:    d.prepareErrorsTotal,
		UnprepareSuccessTotal: d.unprepareSuccessTotal,
		UnprepareErrorsTotal:  d.unprepareErrorsTotal,
	}
}

// GetInfo answers kubelet's pluginregistration discovery call.
func (d *Driver) GetInfo(_ context.Context, _ *registerapi.InfoRequest) (*registerapi.PluginInfo, error) {
	return &registerapi.PluginInfo{
		Type:              registerapi.DRAPlugin,
		Name:              d.cfg.DriverName,
		Endpoint:          d.cfg.Endpoint,
		SupportedVersions: []string{"v1beta1.DRAPlugin"},
	}, nil
}

// NotifyRegistrationStatus logs kubelet's registration outcome.
func (d *Driver) NotifyRegistrationStatus(_ context.Context, status *registerapi.RegistrationStatus) (*registerapi.RegistrationStatusResponse, error) {
	if !status.PluginRegistered {
		d.logger.Printf("kubelet plugin registration failed: %s", status.Error)
	} else {
		d.logger.Printf("registered DRA plugin %s with kubelet", d.cfg.DriverName)
	}
	return &registerapi.RegistrationStatusResponse{}, nil
}

func (d *Driver) generateToken() ([32]byte, error) {
	var tok [32]byte
	for attempt := 0; attempt < 4; attempt++ {
		if _, err := io.ReadFull(d.randReader, tok[:]); err != nil {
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

func (d *Driver) clampQuotas(memBytes, apBytes uint64) (uint64, uint64) {
	if memBytes == 0 {
		memBytes = defaultClaimMemBytes
	}
	if memBytes > d.usableMemory {
		memBytes = d.usableMemory
	}
	if apBytes == 0 {
		// Derive a proportional aperture share when a claim omits an explicit aperture capacity.
		apBytes = (d.totalAperture * (memBytes >> 20)) / maxUint64(1, d.usableMemory>>20)
	}
	minAp := d.cfg.MinApertureBytes
	if minAp > d.totalAperture {
		minAp = d.totalAperture
	}
	if apBytes < minAp {
		apBytes = minAp
	}
	if apBytes > d.totalAperture {
		apBytes = d.totalAperture
	}
	if d.hostPageSize > 0 {
		apBytes = (apBytes / d.hostPageSize) * d.hostPageSize
		if apBytes < d.hostPageSize {
			apBytes = d.hostPageSize
		}
	}
	return memBytes, apBytes
}

func maxUint64(a, b uint64) uint64 {
	if a > b {
		return a
	}
	return b
}

// NodePrepareResources grants per-claim host quotas and writes a CDI JSON spec for each claim.
func (d *Driver) NodePrepareResources(ctx context.Context, req *drapb.NodePrepareResourcesRequest) (*drapb.NodePrepareResourcesResponse, error) {
	resp := &drapb.NodePrepareResourcesResponse{
		Claims: make(map[string]*drapb.NodePrepareResourceResponse, len(req.Claims)),
	}
	for _, claim := range req.Claims {
		resp.Claims[claim.UID] = d.prepareOne(ctx, claim)
	}
	return resp, nil
}

func (d *Driver) prepareOne(ctx context.Context, claim *drapb.Claim) *drapb.NodePrepareResourceResponse {
	d.mu.Lock()
	if existing, ok := d.claims[claim.UID]; ok {
		d.mu.Unlock()
		return &drapb.NodePrepareResourceResponse{
			Devices: []*drapb.Device{
				{
					RequestNames: append([]string(nil), existing.requestNames...),
					PoolName:     existing.poolName,
					DeviceName:   existing.deviceName,
					CDIDeviceIDs: []string{existing.cdiDeviceID},
				},
			},
		}
	}
	d.mu.Unlock()

	var alloc ClaimAllocation
	if d.claimFetcher != nil {
		var err error
		alloc, err = d.claimFetcher.GetClaimAllocation(ctx, claim.Namespace, claim.Name, d.cfg.DriverName)
		if err != nil {
			d.mu.Lock()
			d.prepareErrorsTotal++
			d.mu.Unlock()
			return &drapb.NodePrepareResourceResponse{Error: err.Error()}
		}
	}
	if alloc.PoolName == "" {
		alloc.PoolName = d.cfg.NodeName
	}
	if alloc.DeviceName == "" {
		alloc.DeviceName = defaultDeviceName
	}

	memBytes, apBytes := d.clampQuotas(alloc.MemoryBytes, alloc.ApertureBytes)
	env := []string{
		"METAL_VIRTIO_GPU_MEMORY_BYTES=" + strconv.FormatUint(memBytes, 10),
		"METAL_VIRTIO_APERTURE_BYTES=" + strconv.FormatUint(apBytes, 10),
	}

	var tok [32]byte
	hasGrant := false
	if d.quotaClient != nil {
		var err error
		tok, err = d.generateToken()
		if err != nil {
			d.mu.Lock()
			d.prepareErrorsTotal++
			d.mu.Unlock()
			return &drapb.NodePrepareResourceResponse{Error: err.Error()}
		}
		grant := QuotaGrant{
			Token:            tok,
			MaxBytes:         memBytes,
			MaxApertureBytes: apBytes,
			MaxBlobs:         d.cfg.MaxBlobsPerPod,
			MaxContexts:      d.cfg.MaxContextsPerPod,
		}
		if err := d.quotaClient.Grant(grant); err != nil {
			d.mu.Lock()
			d.prepareErrorsTotal++
			d.mu.Unlock()
			return &drapb.NodePrepareResourceResponse{
				Error: fmt.Sprintf("register host quota grant for claim %s: %v", claim.UID, err),
			}
		}
		hasGrant = true
		env = append(env, "METAL_VIRTIO_QUOTA_TOKEN="+hex.EncodeToString(tok[:]))
	}

	cdiID, err := WriteCDISpec(d.cfg.CDIDir, d.cfg.DriverName, claim.UID, d.cfg.RenderNode, env, d.cfg.RenderGID)
	if err != nil {
		if hasGrant && d.quotaClient != nil {
			_ = d.quotaClient.Revoke(tok)
		}
		d.mu.Lock()
		d.prepareErrorsTotal++
		d.mu.Unlock()
		return &drapb.NodePrepareResourceResponse{Error: err.Error()}
	}

	rec := &preparedClaim{
		claimUID:      claim.UID,
		requestNames:  append([]string(nil), alloc.RequestNames...),
		poolName:      alloc.PoolName,
		deviceName:    alloc.DeviceName,
		cdiDeviceID:   cdiID,
		token:         tok,
		hasHostGrant:  hasGrant,
		memoryBytes:   memBytes,
		apertureBytes: apBytes,
	}

	d.mu.Lock()
	d.claims[claim.UID] = rec
	d.prepareSuccessTotal++
	d.mu.Unlock()

	d.logger.Printf("prepared claim %s/%s (uid=%s, mem=%d MiB, aperture=%d MiB, host-grant=%v, cdi=%s)",
		claim.Namespace, claim.Name, claim.UID, memBytes>>20, apBytes>>20, hasGrant, cdiID)

	return &drapb.NodePrepareResourceResponse{
		Devices: []*drapb.Device{
			{
				RequestNames: append([]string(nil), rec.requestNames...),
				PoolName:     rec.poolName,
				DeviceName:   rec.deviceName,
				CDIDeviceIDs: []string{cdiID},
			},
		},
	}
}

// NodeUnprepareResources immediately revokes host pod quota grants and deletes CDI specs.
func (d *Driver) NodeUnprepareResources(_ context.Context, req *drapb.NodeUnprepareResourcesRequest) (*drapb.NodeUnprepareResourcesResponse, error) {
	resp := &drapb.NodeUnprepareResourcesResponse{
		Claims: make(map[string]*drapb.NodeUnprepareResourceResponse, len(req.Claims)),
	}
	for _, claim := range req.Claims {
		resp.Claims[claim.UID] = d.unprepareOne(claim)
	}
	return resp, nil
}

func (d *Driver) unprepareOne(claim *drapb.Claim) *drapb.NodeUnprepareResourceResponse {
	d.mu.Lock()
	rec := d.claims[claim.UID]
	delete(d.claims, claim.UID)
	d.mu.Unlock()

	var firstErr error
	if rec != nil && rec.hasHostGrant && d.quotaClient != nil {
		if err := d.quotaClient.Revoke(rec.token); err != nil {
			d.logger.Printf("warning: revoking host grant for claim %s failed: %v", claim.UID, err)
			firstErr = err
		}
	}
	if err := RemoveCDISpec(d.cfg.CDIDir, claim.UID); err != nil && firstErr == nil {
		firstErr = err
	}

	d.mu.Lock()
	if firstErr != nil {
		d.unprepareErrorsTotal++
	} else {
		d.unprepareSuccessTotal++
	}
	d.mu.Unlock()

	if firstErr != nil {
		return &drapb.NodeUnprepareResourceResponse{Error: firstErr.Error()}
	}
	if rec != nil {
		d.logger.Printf("unprepared claim %s/%s (uid=%s, host-grant-revoked=%v)",
			claim.Namespace, claim.Name, claim.UID, rec.hasHostGrant)
	}
	return &drapb.NodeUnprepareResourceResponse{}
}
