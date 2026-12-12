package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"google.golang.org/grpc/metadata"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

func sampleCaps(memGiB, shmGiB uint64) Caps {
	return Caps{
		Magic:                        mtlvMagic,
		Version:                      mtlvCapsetVersion,
		ShmSize:                      shmGiB << 30,
		HostPageSize:                 16384,
		MaxBufferBindings:            31,
		Name:                         "Apple M6",
		MaxBufferLength:              16 << 30,
		RecommendedMaxWorkingSetSize: memGiB << 30,
		MaxThreadgroupMemoryLength:   32768,
		HasUnifiedMemory:             true,
		Location:                     0,
		Families:                     []int32{1001, 1009, 1011},
	}
}

func encodeCaps(c Caps) []byte {
	buf := make([]byte, mtlvCapsSize)
	le := binary.LittleEndian
	le.PutUint32(buf[0:4], c.Magic)
	le.PutUint32(buf[4:8], c.Version)
	le.PutUint64(buf[8:16], c.ShmSize)
	le.PutUint32(buf[16:20], c.HostPageSize)
	le.PutUint32(buf[20:24], c.MaxBufferBindings)
	copy(buf[24:151], c.Name)
	le.PutUint64(buf[152:160], c.MaxBufferLength)
	le.PutUint64(buf[160:168], c.RecommendedMaxWorkingSetSize)
	le.PutUint64(buf[168:176], c.MaxThreadgroupMemoryLength)
	if c.HasUnifiedMemory {
		le.PutUint32(buf[176:180], 1)
	}
	le.PutUint32(buf[180:184], c.Location)
	le.PutUint32(buf[184:188], uint32(len(c.Families)))
	for i, fam := range c.Families {
		le.PutUint32(buf[188+i*4:192+i*4], uint32(fam))
	}
	return buf
}

type mockQuotaClient struct {
	grants    []QuotaGrant
	revokes   [][32]byte
	grantErr  error
	revokeErr error
}

func (m *mockQuotaClient) Grant(g QuotaGrant) error {
	if m.grantErr != nil {
		return m.grantErr
	}
	m.grants = append(m.grants, g)
	return nil
}

func (m *mockQuotaClient) Revoke(tok [32]byte) error {
	m.revokes = append(m.revokes, tok)
	return m.revokeErr
}

func (m *mockQuotaClient) Close() error { return nil }

func TestParseCapsValidAndInvalid(t *testing.T) {
	want := sampleCaps(24, 8)
	raw := encodeCaps(want)

	got, err := ParseCaps(raw)
	if err != nil {
		t.Fatalf("ParseCaps failed: %v", err)
	}
	if got.Name != "Apple M6" {
		t.Fatalf("Name = %q, want Apple M6", got.Name)
	}
	if got.RecommendedMaxWorkingSetSize != 24<<30 {
		t.Fatalf("WorkingSet = %d, want %d", got.RecommendedMaxWorkingSetSize, uint64(24)<<30)
	}
	if got.ShmSize != 8<<30 {
		t.Fatalf("ShmSize = %d, want %d", got.ShmSize, uint64(8)<<30)
	}
	if len(got.Families) != 3 || got.Families[2] != 1011 {
		t.Fatalf("Families = %v, want [1001 1009 1011]", got.Families)
	}

	if _, err := ParseCaps(raw[:100]); err == nil {
		t.Fatalf("expected error on truncated caps")
	}
	badMagic := append([]byte(nil), raw...)
	badMagic[0] = 0
	if _, err := ParseCaps(badMagic); err == nil {
		t.Fatalf("expected error on bad magic")
	}
	badFam := append([]byte(nil), raw...)
	binary.LittleEndian.PutUint32(badFam[184:188], 99)
	if _, err := ParseCaps(badFam); err == nil {
		t.Fatalf("expected error on out-of-range family count")
	}
}

func TestLoadAdminKeyHexAndRaw(t *testing.T) {
	dir := t.TempDir()

	hexPath := filepath.Join(dir, "key.hex")
	if err := os.WriteFile(hexPath, []byte(strings.Repeat("ab", 32)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	key, err := LoadAdminKey(hexPath)
	if err != nil {
		t.Fatalf("LoadAdminKey hex failed: %v", err)
	}
	for i, b := range key {
		if b != 0xab {
			t.Fatalf("key[%d] = 0x%02x, want 0xab", i, b)
		}
	}

	rawPath := filepath.Join(dir, "key.bin")
	if err := os.WriteFile(rawPath, bytes.Repeat([]byte{0x42}, 32), 0o600); err != nil {
		t.Fatal(err)
	}
	key, err = LoadAdminKey(rawPath)
	if err != nil {
		t.Fatalf("LoadAdminKey raw failed: %v", err)
	}
	if key[0] != 0x42 || key[31] != 0x42 {
		t.Fatalf("unexpected raw key bytes")
	}

	zeroPath := filepath.Join(dir, "zero.hex")
	if err := os.WriteFile(zeroPath, []byte(strings.Repeat("00", 32)), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadAdminKey(zeroPath); err == nil {
		t.Fatalf("expected error on all-zero key")
	}

	shortPath := filepath.Join(dir, "short.hex")
	if err := os.WriteFile(shortPath, []byte("abcd"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadAdminKey(shortPath); err == nil {
		t.Fatalf("expected error on short key")
	}
}

func TestWireEncodersMatchHostProtocol(t *testing.T) {
	var adminKey, tok [32]byte
	for i := range adminKey {
		adminKey[i] = byte(i + 1)
		tok[i] = byte(0xf0 - i)
	}

	setup := EncodeSetupRecord(7, 11, 12)
	if len(setup) != 20 {
		t.Fatalf("setup len = %d, want 20", len(setup))
	}
	le := binary.LittleEndian
	if le.Uint32(setup[0:4]) != mtlvOpSetup || le.Uint32(setup[4:8]) != 20 ||
		le.Uint32(setup[8:12]) != 7 || le.Uint32(setup[12:16]) != 11 || le.Uint32(setup[16:20]) != 12 {
		t.Fatalf("unexpected setup record bytes: %x", setup)
	}

	grant := EncodeQuotaGrantRecord(9, adminKey, QuotaGrant{
		Token:            tok,
		MaxBytes:         4 << 30,
		MaxApertureBytes: 2 << 30,
		MaxBlobs:         128,
		MaxContexts:      3,
	})
	if len(grant) != 100 {
		t.Fatalf("grant len = %d, want 100", len(grant))
	}
	if le.Uint32(grant[0:4]) != mtlvOpQuotaGrant || le.Uint32(grant[4:8]) != 100 || le.Uint32(grant[8:12]) != 9 {
		t.Fatalf("unexpected grant header")
	}
	if !bytes.Equal(grant[12:44], adminKey[:]) || !bytes.Equal(grant[44:76], tok[:]) {
		t.Fatalf("grant adminKey/token mismatch")
	}
	if le.Uint64(grant[76:84]) != 4<<30 || le.Uint64(grant[84:92]) != 2<<30 ||
		le.Uint32(grant[92:96]) != 128 || le.Uint32(grant[96:100]) != 3 {
		t.Fatalf("grant numeric fields mismatch")
	}

	revoke := EncodeQuotaRevokeRecord(10, adminKey, tok)
	if len(revoke) != 76 {
		t.Fatalf("revoke len = %d, want 76", len(revoke))
	}
	if le.Uint32(revoke[0:4]) != mtlvOpQuotaRevoke || le.Uint32(revoke[4:8]) != 76 || le.Uint32(revoke[8:12]) != 10 {
		t.Fatalf("unexpected revoke header")
	}
	if !bytes.Equal(revoke[12:44], adminKey[:]) || !bytes.Equal(revoke[44:76], tok[:]) {
		t.Fatalf("revoke adminKey/token mismatch")
	}

	replyBuf := make([]byte, 64)
	le.PutUint32(replyBuf[0:4], 10)
	le.PutUint32(replyBuf[4:8], uint32(0xffffffff)) // -1
	copy(replyBuf[16:], "quota admin key refused\x00")
	le.PutUint32(replyBuf[8:12], 24)
	seq, errCode, payload, err := ParseReplyHeader(replyBuf)
	if err != nil {
		t.Fatalf("ParseReplyHeader failed: %v", err)
	}
	if seq != 10 || errCode != -1 || replyErrorMessage(payload) != "quota admin key refused" {
		t.Fatalf("unexpected parsed reply: seq=%d err=%d msg=%q", seq, errCode, replyErrorMessage(payload))
	}
}

func TestPlanAllocationProportionalApertureAndClamping(t *testing.T) {
	// 24 GiB working set, 2 GiB reserve => 22 GiB usable (22 units), 8 GiB aperture.
	p, err := NewPlugin(Config{ReserveBytes: 2 << 30}, sampleCaps(24, 8), nil, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}
	if p.TotalUnits() != 22 {
		t.Fatalf("TotalUnits = %d, want 22", p.TotalUnits())
	}

	// Half the node (11 units) gets 11 GiB memory and 4 GiB aperture.
	half, err := p.PlanAllocation(11)
	if err != nil {
		t.Fatalf("PlanAllocation(11): %v", err)
	}
	if half.MemoryBytes != 11<<30 {
		t.Fatalf("half.MemoryBytes = %d, want %d", half.MemoryBytes, uint64(11)<<30)
	}
	if half.ApertureBytes != 4<<30 {
		t.Fatalf("half.ApertureBytes = %d, want %d", half.ApertureBytes, uint64(4)<<30)
	}

	// 1 unit gets 1 GiB memory and proportional 8GiB/22 (~372 MiB) aligned to 16 KiB.
	one, err := p.PlanAllocation(1)
	if err != nil {
		t.Fatalf("PlanAllocation(1): %v", err)
	}
	if one.MemoryBytes != 1<<30 {
		t.Fatalf("one.MemoryBytes = %d, want 1 GiB", one.MemoryBytes)
	}
	if one.ApertureBytes%16384 != 0 {
		t.Fatalf("one.ApertureBytes = %d not 16 KiB aligned", one.ApertureBytes)
	}
	if one.ApertureBytes < 256<<20 || one.ApertureBytes > 512<<20 {
		t.Fatalf("one.ApertureBytes = %d out of expected range", one.ApertureBytes)
	}

	// Oversubscription is rejected.
	if _, err := p.PlanAllocation(23); err == nil {
		t.Fatalf("expected error requesting more units than node capacity")
	}
}

func TestAllocateInjectsEnvAndGrantsQuota(t *testing.T) {
	qc := &mockQuotaClient{}
	p, err := NewPlugin(Config{MaxBlobsPerPod: 64, MaxContextsPerPod: 2}, sampleCaps(16, 8), qc, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}

	resp, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-0000", "gpu-mem-0001", "gpu-mem-0002", "gpu-mem-0003"}},
		},
	})
	if err != nil {
		t.Fatalf("Allocate failed: %v", err)
	}
	if len(resp.ContainerResponses) != 1 {
		t.Fatalf("got %d responses, want 1", len(resp.ContainerResponses))
	}
	cr := resp.ContainerResponses[0]
	if len(cr.Devices) != 1 || cr.Devices[0].HostPath != defaultRenderNode || cr.Devices[0].Permissions != "rw" {
		t.Fatalf("unexpected devices: %+v", cr.Devices)
	}
	if cr.Envs["METAL_VIRTIO_GPU_MEMORY_BYTES"] != strconv.FormatUint(4<<30, 10) {
		t.Fatalf("unexpected mem env: %q", cr.Envs["METAL_VIRTIO_GPU_MEMORY_BYTES"])
	}
	if cr.Envs["METAL_VIRTIO_APERTURE_BYTES"] != strconv.FormatUint(2<<30, 10) {
		t.Fatalf("unexpected aperture env: %q", cr.Envs["METAL_VIRTIO_APERTURE_BYTES"])
	}

	tokHex := cr.Envs["METAL_VIRTIO_QUOTA_TOKEN"]
	if len(tokHex) != 64 {
		t.Fatalf("token hex length = %d, want 64", len(tokHex))
	}
	if len(qc.grants) != 1 {
		t.Fatalf("grants count = %d, want 1", len(qc.grants))
	}
	g := qc.grants[0]
	if hex.EncodeToString(g.Token[:]) != tokHex {
		t.Fatalf("granted token does not match injected env token")
	}
	if g.MaxBytes != 4<<30 || g.MaxApertureBytes != 2<<30 || g.MaxBlobs != 64 || g.MaxContexts != 2 {
		t.Fatalf("unexpected grant values: %+v", g)
	}
}

func TestAllocateRevokesPreviousGrantOnDeviceReuse(t *testing.T) {
	qc := &mockQuotaClient{}
	p, err := NewPlugin(Config{}, sampleCaps(8, 4), qc, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}

	// Pod A gets units 0 and 1; Pod B gets units 2 and 3.
	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-0000", "gpu-mem-0001"}},
			{DevicesIDs: []string{"gpu-mem-0002", "gpu-mem-0003"}},
		},
	}); err != nil {
		t.Fatalf("initial Allocate failed: %v", err)
	}
	if len(qc.grants) != 2 || len(qc.revokes) != 0 {
		t.Fatalf("expected 2 grants and 0 revokes, got %d/%d", len(qc.grants), len(qc.revokes))
	}
	podAToken := qc.grants[0].Token
	podBToken := qc.grants[1].Token

	// Pod A exits and kubelet reassigns gpu-mem-0000 to Pod C. Only Pod A's token should be revoked.
	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-0000"}},
		},
	}); err != nil {
		t.Fatalf("reuse Allocate failed: %v", err)
	}
	if len(qc.revokes) != 1 || qc.revokes[0] != podAToken {
		t.Fatalf("expected Pod A token to be revoked, got %d revokes", len(qc.revokes))
	}
	if len(qc.grants) != 3 || qc.grants[2].Token == podAToken || qc.grants[2].Token == podBToken {
		t.Fatalf("expected fresh third token distinct from prior tokens")
	}
}

func TestAllocateFailsClosedWhenHostRefusesGrant(t *testing.T) {
	qc := &mockQuotaClient{grantErr: errors.New("quota admin key refused")}
	p, err := NewPlugin(Config{}, sampleCaps(8, 4), qc, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}

	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-0000"}},
		},
	}); err == nil {
		t.Fatalf("expected Allocate to fail when host refuses quota grant")
	}
}

func TestAllocateRejectsUnknownOrDuplicateDeviceIDs(t *testing.T) {
	p, err := NewPlugin(Config{}, sampleCaps(4, 2), nil, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}

	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-9999"}},
		},
	}); err == nil {
		t.Fatalf("expected error on unknown device ID")
	}

	if _, err := p.Allocate(context.Background(), &pluginapi.AllocateRequest{
		ContainerRequests: []*pluginapi.ContainerAllocateRequest{
			{DevicesIDs: []string{"gpu-mem-0000", "gpu-mem-0000"}},
		},
	}); err == nil {
		t.Fatalf("expected error on duplicate device ID")
	}
}

type fakeListAndWatchStream struct {
	ctx       context.Context
	responses []*pluginapi.ListAndWatchResponse
}

func (f *fakeListAndWatchStream) Send(r *pluginapi.ListAndWatchResponse) error {
	f.responses = append(f.responses, r)
	return nil
}
func (f *fakeListAndWatchStream) SetHeader(metadata.MD) error  { return nil }
func (f *fakeListAndWatchStream) SendHeader(metadata.MD) error { return nil }
func (f *fakeListAndWatchStream) SetTrailer(metadata.MD)       {}
func (f *fakeListAndWatchStream) Context() context.Context     { return f.ctx }
func (f *fakeListAndWatchStream) SendMsg(any) error            { return nil }
func (f *fakeListAndWatchStream) RecvMsg(any) error            { return nil }

func TestListAndWatchAdvertisesHealthyCapacityUnits(t *testing.T) {
	p, err := NewPlugin(Config{}, sampleCaps(6, 4), nil, nil)
	if err != nil {
		t.Fatalf("NewPlugin: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	stream := &fakeListAndWatchStream{ctx: ctx}
	done := make(chan error, 1)
	go func() {
		done <- p.ListAndWatch(&pluginapi.Empty{}, stream)
	}()

	p.Stop()
	cancel()
	<-done

	if len(stream.responses) != 1 {
		t.Fatalf("got %d ListAndWatch messages, want 1", len(stream.responses))
	}
	devs := stream.responses[0].Devices
	if len(devs) != 6 {
		t.Fatalf("advertised %d devices, want 6", len(devs))
	}
	for i, d := range devs {
		if d.Health != pluginapi.Healthy {
			t.Fatalf("device %d health = %s, want Healthy", i, d.Health)
		}
	}
}
