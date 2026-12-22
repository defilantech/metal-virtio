package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	drapb "k8s.io/kubelet/pkg/apis/dra/v1beta1"
	registerapi "k8s.io/kubelet/pkg/apis/pluginregistration/v1"
)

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
	if m.revokeErr != nil {
		return m.revokeErr
	}
	m.revokes = append(m.revokes, tok)
	return nil
}

func (m *mockQuotaClient) Close() error { return nil }

type mockClaimFetcher struct {
	alloc ClaimAllocation
	err   error
}

func (m *mockClaimFetcher) GetClaimAllocation(_ context.Context, _, _, _ string) (ClaimAllocation, error) {
	return m.alloc, m.err
}

func TestParseQuantityBytes(t *testing.T) {
	cases := []struct {
		in   string
		want uint64
	}{
		{"0", 0},
		{"16384", 16384},
		{"512Mi", 512 << 20},
		{"8Gi", 8 << 30},
		{"1Ti", 1 << 40},
		{"2G", 2_000_000_000},
		{"64Ki", 64 << 10},
	}
	for _, tc := range cases {
		got, err := ParseQuantityBytes(tc.in)
		if err != nil {
			t.Fatalf("ParseQuantityBytes(%q) unexpected error: %v", tc.in, err)
		}
		if got != tc.want {
			t.Errorf("ParseQuantityBytes(%q) = %d, want %d", tc.in, got, tc.want)
		}
	}
	for _, bad := range []string{"", "-1Gi", "8Pi", "abc"} {
		if _, err := ParseQuantityBytes(bad); err == nil {
			t.Errorf("ParseQuantityBytes(%q) succeeded, expected error", bad)
		}
	}
}

func TestBuildResourceSliceAndPublishUpdate(t *testing.T) {
	caps := Caps{
		Name:                         "Apple M5 Max",
		ShmSize:                      16 << 30,
		HostPageSize:                 16384,
		RecommendedMaxWorkingSetSize: 107 << 30,
		HasUnifiedMemory:             true,
		Families:                     []int32{1009, 1010, 5001, 5002},
	}
	slice := BuildResourceSlice("macnode", defaultDriverName, caps, 100<<30, 16<<30)
	raw, err := json.Marshal(slice)
	if err != nil {
		t.Fatalf("marshal ResourceSlice: %v", err)
	}
	s := string(raw)
	for _, want := range []string{
		`"allowMultipleAllocations":true`,
		`"metal.name":{"string":"Apple M5 Max"}`,
		`"metal.appleFamily":{"int":10}`,
		`"host.pageSize":{"int":16384}`,
		`"memory"`,
		`"aperture"`,
	} {
		if !strings.Contains(s, want) {
			t.Errorf("ResourceSlice missing %s:\n%s", want, s)
		}
	}

	// Simulate 409 Conflict on POST -> GET resourceVersion -> PUT update, plus ResourceClaim fetch.
	var sawPut bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/apis/resource.k8s.io/v1/resourceslices":
			w.WriteHeader(http.StatusConflict)
		case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/apis/resource.k8s.io/v1/resourceslices/"):
			_, _ = w.Write([]byte(`{"metadata":{"resourceVersion":"42"}}`))
		case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/apis/resource.k8s.io/v1/resourceslices/"):
			sawPut = true
			w.WriteHeader(http.StatusOK)
		case r.Method == http.MethodGet && r.URL.Path == "/apis/resource.k8s.io/v1/namespaces/default/resourceclaims/claim-a":
			_, _ = w.Write([]byte(`{
				"status": {
					"allocation": {
						"devices": {
							"results": [{
								"request": "gpu",
								"driver": "gpu.metal-virtio.dev",
								"pool": "macnode",
								"device": "metal-gpu-0",
								"consumedCapacity": {
									"memory": "8Gi",
									"aperture": "2Gi"
								}
							}]
						}
					}
				}
			}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	client := NewK8sClientWithHTTP(srv.URL, "test-token", srv.Client())
	if err := client.PublishResourceSlice(context.Background(), slice); err != nil {
		t.Fatalf("PublishResourceSlice: %v", err)
	}
	if !sawPut {
		t.Fatalf("expected PUT update after 409 Conflict")
	}

	alloc, err := client.GetClaimAllocation(context.Background(), "default", "claim-a", defaultDriverName)
	if err != nil {
		t.Fatalf("GetClaimAllocation: %v", err)
	}
	if alloc.MemoryBytes != 8<<30 || alloc.ApertureBytes != 2<<30 || alloc.DeviceName != "metal-gpu-0" {
		t.Fatalf("unexpected allocation: %+v", alloc)
	}
}

func TestNodePrepareAndUnprepareLifecycleWithCDIAndHostGrants(t *testing.T) {
	cdiDir := t.TempDir()
	gid := uint32(993)
	caps := Caps{
		Name:                         "Apple M5 Max",
		ShmSize:                      16 << 30,
		HostPageSize:                 16384,
		RecommendedMaxWorkingSetSize: 96 << 30,
	}
	qc := &mockQuotaClient{}
	fetcher := &mockClaimFetcher{
		alloc: ClaimAllocation{
			RequestNames:  []string{"gpu"},
			PoolName:      "macnode",
			DeviceName:    "metal-gpu-0",
			MemoryBytes:   12 << 30,
			ApertureBytes: 3 << 30,
		},
	}

	drv, err := NewDriver(Config{
		NodeName:   "macnode",
		CDIDir:     cdiDir,
		Endpoint:   "/var/lib/kubelet/plugins/gpu.metal-virtio.dev/dra.sock",
		RenderGID:  &gid,
		RenderNode: "/dev/dri/renderD128",
	}, caps, fetcher, qc, nil)
	if err != nil {
		t.Fatalf("NewDriver: %v", err)
	}

	// Verify plugin registration info.
	info, err := drv.GetInfo(context.Background(), &registerapi.InfoRequest{})
	if err != nil {
		t.Fatalf("GetInfo: %v", err)
	}
	if info.Type != registerapi.DRAPlugin || info.Name != defaultDriverName {
		t.Fatalf("unexpected PluginInfo: %+v", info)
	}

	claim := &drapb.Claim{Namespace: "default", UID: "uid-1234", Name: "qwen-claim"}
	prep, err := drv.NodePrepareResources(context.Background(), &drapb.NodePrepareResourcesRequest{
		Claims: []*drapb.Claim{claim},
	})
	if err != nil {
		t.Fatalf("NodePrepareResources: %v", err)
	}
	res := prep.Claims[claim.UID]
	if res == nil || res.Error != "" || len(res.Devices) != 1 {
		t.Fatalf("unexpected prepare response: %+v", res)
	}
	wantCDI := "gpu.metal-virtio.dev/gpu=claim-uid-1234"
	if len(res.Devices[0].CDIDeviceIDs) != 1 || res.Devices[0].CDIDeviceIDs[0] != wantCDI {
		t.Fatalf("CDIDeviceIDs = %v, want [%s]", res.Devices[0].CDIDeviceIDs, wantCDI)
	}
	if len(qc.grants) != 1 || qc.grants[0].MaxBytes != 12<<30 || qc.grants[0].MaxApertureBytes != 3<<30 {
		t.Fatalf("unexpected host grants: %+v", qc.grants)
	}

	// Inspect written CDI JSON file.
	cdiPath := CDISpecPath(cdiDir, claim.UID)
	data, err := os.ReadFile(cdiPath)
	if err != nil {
		t.Fatalf("read CDI file: %v", err)
	}
	var spec CDISpec
	if err := json.Unmarshal(data, &spec); err != nil {
		t.Fatalf("unmarshal CDI file: %v", err)
	}
	if spec.Version != "0.6.0" || spec.Kind != "gpu.metal-virtio.dev/gpu" || len(spec.Devices) != 1 {
		t.Fatalf("unexpected CDI spec: %+v", spec)
	}
	edits := spec.Devices[0].ContainerEdits
	if len(edits.AdditionalGids) != 1 || edits.AdditionalGids[0] != 993 {
		t.Fatalf("expected render GID 993 in CDI edits, got %v", edits.AdditionalGids)
	}
	envJoined := strings.Join(edits.Env, "\n")
	if !strings.Contains(envJoined, "METAL_VIRTIO_QUOTA_TOKEN=") || !strings.Contains(envJoined, "METAL_VIRTIO_GPU_MEMORY_BYTES=12884901888") {
		t.Fatalf("unexpected CDI env:\n%s", envJoined)
	}

	// Idempotent second Prepare must not issue a duplicate host grant.
	if _, err := drv.NodePrepareResources(context.Background(), &drapb.NodePrepareResourcesRequest{
		Claims: []*drapb.Claim{claim},
	}); err != nil {
		t.Fatalf("idempotent NodePrepareResources: %v", err)
	}
	if len(qc.grants) != 1 {
		t.Fatalf("expected 1 host grant after idempotent prepare, got %d", len(qc.grants))
	}

	// Check metrics while prepared.
	mrec := httptest.NewRecorder()
	MetricsHandler(drv).ServeHTTP(mrec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	if !strings.Contains(mrec.Body.String(), "metal_virtio_dra_prepared_claims 1") {
		t.Fatalf("expected prepared_claims 1 in metrics:\n%s", mrec.Body.String())
	}

	// NodeUnprepareResources must immediately revoke the host grant and remove the CDI file.
	unprep, err := drv.NodeUnprepareResources(context.Background(), &drapb.NodeUnprepareResourcesRequest{
		Claims: []*drapb.Claim{claim},
	})
	if err != nil {
		t.Fatalf("NodeUnprepareResources: %v", err)
	}
	if unprep.Claims[claim.UID].Error != "" {
		t.Fatalf("unprepare error: %s", unprep.Claims[claim.UID].Error)
	}
	if len(qc.revokes) != 1 || qc.revokes[0] != qc.grants[0].Token {
		t.Fatalf("expected immediate host grant revocation, got %d revokes", len(qc.revokes))
	}
	if _, err := os.Stat(cdiPath); !os.IsNotExist(err) {
		t.Fatalf("expected CDI spec %s to be deleted after unprepare", cdiPath)
	}
}

func TestNodePrepareFailsClosedOnHostGrantError(t *testing.T) {
	cdiDir := t.TempDir()
	caps := Caps{
		Name:                         "Apple M5 Max",
		ShmSize:                      8 << 30,
		HostPageSize:                 16384,
		RecommendedMaxWorkingSetSize: 32 << 30,
	}
	qc := &mockQuotaClient{grantErr: errors.New("quota admin key refused")}
	drv, err := NewDriver(Config{NodeName: "macnode", CDIDir: cdiDir}, caps, nil, qc, nil)
	if err != nil {
		t.Fatalf("NewDriver: %v", err)
	}

	claim := &drapb.Claim{Namespace: "default", UID: "uid-fail", Name: "bad"}
	resp, err := drv.NodePrepareResources(context.Background(), &drapb.NodePrepareResourcesRequest{
		Claims: []*drapb.Claim{claim},
	})
	if err != nil {
		t.Fatalf("NodePrepareResources: %v", err)
	}
	if resp.Claims[claim.UID].Error == "" {
		t.Fatalf("expected per-claim error when host refuses grant")
	}
	if _, err := os.Stat(CDISpecPath(cdiDir, claim.UID)); !os.IsNotExist(err) {
		t.Fatalf("CDI spec should not exist when host grant fails")
	}
}
