package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	serviceAccountTokenPath = "/var/run/secrets/kubernetes.io/serviceaccount/token"
	serviceAccountCAPath    = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
)

// ClaimAllocation holds the capacities allocated to a ResourceClaim for this driver.
type ClaimAllocation struct {
	RequestNames  []string
	PoolName      string
	DeviceName    string
	MemoryBytes   uint64
	ApertureBytes uint64
}

// ClaimFetcher resolves a ResourceClaim's allocated capacities from the Kubernetes API server.
type ClaimFetcher interface {
	GetClaimAllocation(ctx context.Context, namespace, name, driverName string) (ClaimAllocation, error)
}

// K8sClient is a minimal in-cluster Kubernetes REST client for resource.k8s.io/v1 ResourceSlices
// and ResourceClaims (avoiding heavyweight client-go dependencies).
type K8sClient struct {
	baseURL    string
	token      string
	httpClient *http.Client
}

// NewInClusterK8sClient builds a REST client using the pod's mounted ServiceAccount credentials.
func NewInClusterK8sClient() (*K8sClient, error) {
	host := os.Getenv("KUBERNETES_SERVICE_HOST")
	port := os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, fmt.Errorf("KUBERNETES_SERVICE_HOST/PORT not set (not running in-cluster)")
	}
	tokBytes, err := os.ReadFile(serviceAccountTokenPath)
	if err != nil {
		return nil, fmt.Errorf("read service account token: %w", err)
	}
	caBytes, err := os.ReadFile(serviceAccountCAPath)
	if err != nil {
		return nil, fmt.Errorf("read service account CA: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caBytes) {
		return nil, fmt.Errorf("failed to parse service account CA PEM")
	}
	return &K8sClient{
		baseURL: "https://" + net.JoinHostPort(host, port),
		token:   strings.TrimSpace(string(tokBytes)),
		httpClient: &http.Client{
			Timeout: 15 * time.Second,
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{
					MinVersion: tls.VersionTLS12,
					RootCAs:    pool,
				},
			},
		},
	}, nil
}

// NewK8sClientWithHTTP builds a K8sClient targeting an arbitrary URL (used in tests).
func NewK8sClientWithHTTP(baseURL, token string, client *http.Client) *K8sClient {
	if client == nil {
		client = &http.Client{Timeout: 10 * time.Second}
	}
	return &K8sClient{
		baseURL:    strings.TrimRight(baseURL, "/"),
		token:      token,
		httpClient: client,
	}
}

// ParseQuantityBytes parses a Kubernetes resource quantity string (e.g. "8Gi", "512Mi", "2G", "16384")
// into an exact non-negative byte count.
func ParseQuantityBytes(raw string) (uint64, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return 0, fmt.Errorf("empty quantity")
	}
	if strings.HasPrefix(s, "-") {
		return 0, fmt.Errorf("negative quantity %q", raw)
	}

	// Split numeric prefix from suffix.
	idx := 0
	for idx < len(s) && (s[idx] >= '0' && s[idx] <= '9') {
		idx++
	}
	if idx == 0 {
		return 0, fmt.Errorf("invalid quantity %q", raw)
	}
	val, err := strconv.ParseUint(s[:idx], 10, 64)
	if err != nil {
		return 0, fmt.Errorf("parse quantity %q: %w", raw, err)
	}
	suffix := s[idx:]
	var mult uint64 = 1
	switch suffix {
	case "":
		mult = 1
	case "Ki":
		mult = 1 << 10
	case "Mi":
		mult = 1 << 20
	case "Gi":
		mult = 1 << 30
	case "Ti":
		mult = 1 << 40
	case "k":
		mult = 1_000
	case "M":
		mult = 1_000_000
	case "G":
		mult = 1_000_000_000
	case "T":
		mult = 1_000_000_000_000
	default:
		return 0, fmt.Errorf("unsupported quantity suffix %q in %q", suffix, raw)
	}
	if val > (^uint64(0))/mult {
		return 0, fmt.Errorf("quantity %q overflows uint64", raw)
	}
	return val * mult, nil
}

// BuildResourceSlice builds a Kubernetes resource.k8s.io/v1 ResourceSlice document advertising one
// multi-allocatable Apple Silicon Metal GPU with independent consumable memory and aperture capacities.
func BuildResourceSlice(nodeName, driverName string, caps Caps, usableMem, usableAperture uint64) map[string]any {
	pageSize := uint64(caps.HostPageSize)
	if pageSize == 0 {
		pageSize = 16384
	}
	maxApple := int64(0)
	for _, f := range caps.Families {
		if f >= 1001 && f <= 1020 && int64(f-1000) > maxApple {
			maxApple = int64(f - 1000)
		}
	}

	sliceName := fmt.Sprintf("%s-%s", nodeName, strings.ReplaceAll(driverName, ".", "-"))
	return map[string]any{
		"apiVersion": "resource.k8s.io/v1",
		"kind":       "ResourceSlice",
		"metadata": map[string]any{
			"name": sliceName,
		},
		"spec": map[string]any{
			"nodeName": nodeName,
			"driver":   driverName,
			"pool": map[string]any{
				"name":               nodeName,
				"generation":         1,
				"resourceSliceCount": 1,
			},
			"devices": []map[string]any{
				{
					"name":                     defaultDeviceName,
					"allowMultipleAllocations": true,
					"attributes": map[string]any{
						"metal.name":          map[string]any{"string": caps.Name},
						"metal.appleFamily":   map[string]any{"int": maxApple},
						"metal.unifiedMemory": map[string]any{"bool": caps.HasUnifiedMemory},
						"host.pageSize":       map[string]any{"int": int64(pageSize)},
					},
					"capacity": map[string]any{
						"memory": map[string]any{
							"value": strconv.FormatUint(usableMem, 10),
							"requestPolicy": map[string]any{
								"default": strconv.FormatUint(defaultClaimMemBytes, 10),
								"validRange": map[string]any{
									"min":  strconv.FormatUint(pageSize, 10),
									"step": strconv.FormatUint(pageSize, 10),
								},
							},
						},
						"aperture": map[string]any{
							"value": strconv.FormatUint(usableAperture, 10),
							"requestPolicy": map[string]any{
								"default": strconv.FormatUint(defaultClaimApertureBytes, 10),
								"validRange": map[string]any{
									"min":  strconv.FormatUint(pageSize, 10),
									"step": strconv.FormatUint(pageSize, 10),
								},
							},
						},
					},
				},
			},
		},
	}
}

func (c *K8sClient) doJSON(ctx context.Context, method, path string, body any) (int, []byte, error) {
	var rdr io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, nil, err
		}
		rdr = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, rdr)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	out, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	return resp.StatusCode, out, err
}

// PublishResourceSlice creates or updates the node's ResourceSlice in Kubernetes.
func (c *K8sClient) PublishResourceSlice(ctx context.Context, slice map[string]any) error {
	status, body, err := c.doJSON(ctx, http.MethodPost, "/apis/resource.k8s.io/v1/resourceslices", slice)
	if err != nil {
		return fmt.Errorf("create ResourceSlice: %w", err)
	}
	if status == http.StatusOK || status == http.StatusCreated {
		return nil
	}
	if status != http.StatusConflict {
		return fmt.Errorf("create ResourceSlice HTTP %d: %s", status, strings.TrimSpace(string(body)))
	}

	meta, _ := slice["metadata"].(map[string]any)
	name, _ := meta["name"].(string)
	getStatus, getBody, err := c.doJSON(ctx, http.MethodGet, "/apis/resource.k8s.io/v1/resourceslices/"+name, nil)
	if err != nil {
		return fmt.Errorf("get existing ResourceSlice %s: %w", name, err)
	}
	if getStatus != http.StatusOK {
		return fmt.Errorf("get existing ResourceSlice %s HTTP %d: %s", name, getStatus, strings.TrimSpace(string(getBody)))
	}
	var existing struct {
		Metadata struct {
			ResourceVersion string `json:"resourceVersion"`
		} `json:"metadata"`
	}
	if err := json.Unmarshal(getBody, &existing); err != nil {
		return fmt.Errorf("decode existing ResourceSlice: %w", err)
	}
	if existing.Metadata.ResourceVersion != "" {
		meta["resourceVersion"] = existing.Metadata.ResourceVersion
	}

	putStatus, putBody, err := c.doJSON(ctx, http.MethodPut, "/apis/resource.k8s.io/v1/resourceslices/"+name, slice)
	if err != nil {
		return fmt.Errorf("update ResourceSlice %s: %w", name, err)
	}
	if putStatus != http.StatusOK && putStatus != http.StatusCreated {
		return fmt.Errorf("update ResourceSlice %s HTTP %d: %s", name, putStatus, strings.TrimSpace(string(putBody)))
	}
	return nil
}

// DeleteResourceSlice deletes the node's ResourceSlice on shutdown (ignoring 404).
func (c *K8sClient) DeleteResourceSlice(ctx context.Context, sliceName string) error {
	status, body, err := c.doJSON(ctx, http.MethodDelete, "/apis/resource.k8s.io/v1/resourceslices/"+sliceName, nil)
	if err != nil {
		return err
	}
	if status != http.StatusOK && status != http.StatusAccepted && status != http.StatusNotFound {
		return fmt.Errorf("delete ResourceSlice %s HTTP %d: %s", sliceName, status, strings.TrimSpace(string(body)))
	}
	return nil
}

type resourceClaimResponse struct {
	Status struct {
		Allocation *struct {
			Devices struct {
				Results []struct {
					Request          string            `json:"request"`
					Driver           string            `json:"driver"`
					Pool             string            `json:"pool"`
					Device           string            `json:"device"`
					ConsumedCapacity map[string]string `json:"consumedCapacity"`
				} `json:"results"`
			} `json:"devices"`
		} `json:"allocation"`
	} `json:"status"`
}

// GetClaimAllocation fetches the ResourceClaim from the API server and aggregates the capacities
// allocated to driverName.
func (c *K8sClient) GetClaimAllocation(ctx context.Context, namespace, name, driverName string) (ClaimAllocation, error) {
	path := fmt.Sprintf("/apis/resource.k8s.io/v1/namespaces/%s/resourceclaims/%s", namespace, name)
	status, body, err := c.doJSON(ctx, http.MethodGet, path, nil)
	if err != nil {
		return ClaimAllocation{}, fmt.Errorf("get ResourceClaim %s/%s: %w", namespace, name, err)
	}
	if status != http.StatusOK {
		return ClaimAllocation{}, fmt.Errorf("get ResourceClaim %s/%s HTTP %d: %s", namespace, name, status, strings.TrimSpace(string(body)))
	}
	var rc resourceClaimResponse
	if err := json.Unmarshal(body, &rc); err != nil {
		return ClaimAllocation{}, fmt.Errorf("decode ResourceClaim %s/%s: %w", namespace, name, err)
	}
	if rc.Status.Allocation == nil {
		return ClaimAllocation{}, fmt.Errorf("ResourceClaim %s/%s has no allocation", namespace, name)
	}

	var alloc ClaimAllocation
	matched := 0
	for _, r := range rc.Status.Allocation.Devices.Results {
		if r.Driver != driverName {
			continue
		}
		matched++
		if r.Request != "" {
			alloc.RequestNames = append(alloc.RequestNames, r.Request)
		}
		if alloc.PoolName == "" {
			alloc.PoolName = r.Pool
		}
		if alloc.DeviceName == "" {
			alloc.DeviceName = r.Device
		}
		if rawMem, ok := r.ConsumedCapacity["memory"]; ok {
			b, err := ParseQuantityBytes(rawMem)
			if err != nil {
				return ClaimAllocation{}, fmt.Errorf("claim %s/%s memory capacity: %w", namespace, name, err)
			}
			alloc.MemoryBytes += b
		}
		if rawAp, ok := r.ConsumedCapacity["aperture"]; ok {
			b, err := ParseQuantityBytes(rawAp)
			if err != nil {
				return ClaimAllocation{}, fmt.Errorf("claim %s/%s aperture capacity: %w", namespace, name, err)
			}
			alloc.ApertureBytes += b
		}
	}
	if matched == 0 {
		return ClaimAllocation{}, fmt.Errorf("ResourceClaim %s/%s has no results for driver %s", namespace, name, driverName)
	}
	return alloc, nil
}
