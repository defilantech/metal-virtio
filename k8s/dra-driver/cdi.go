package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const cdiSpecVersion = "0.6.0"

// CDISpec is a Container Device Interface (CDI) v0.6.0 specification document.
type CDISpec struct {
	Version string      `json:"cdiVersion"`
	Kind    string      `json:"kind"`
	Devices []CDIDevice `json:"devices"`
}

// CDIDevice describes one allocatable CDI device entry for a ResourceClaim.
type CDIDevice struct {
	Name           string            `json:"name"`
	ContainerEdits CDIContainerEdits `json:"containerEdits"`
}

// CDIContainerEdits injects the DRM render node, pod quota environment variables, and optional
// render group GID into the container OCI spec.
type CDIContainerEdits struct {
	Env            []string        `json:"env,omitempty"`
	DeviceNodes    []CDIDeviceNode `json:"deviceNodes,omitempty"`
	AdditionalGids []uint32        `json:"additionalGids,omitempty"`
}

// CDIDeviceNode maps a host device node into the container.
type CDIDeviceNode struct {
	Path        string `json:"path"`
	HostPath    string `json:"hostPath,omitempty"`
	Permissions string `json:"permissions,omitempty"`
}

// SanitizeClaimID turns a Kubernetes ResourceClaim UID into a CDI-safe device name token.
func SanitizeClaimID(uid string) string {
	var b strings.Builder
	b.Grow(len(uid))
	for i := 0; i < len(uid); i++ {
		c := uid[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "unknown"
	}
	return b.String()
}

// CDIDeviceID returns the fully qualified CDI device ID ("<driver>/gpu=claim-<uid>").
func CDIDeviceID(driverName, claimUID string) string {
	return fmt.Sprintf("%s/gpu=claim-%s", driverName, SanitizeClaimID(claimUID))
}

// CDISpecPath returns the JSON file path written for a prepared ResourceClaim.
func CDISpecPath(cdiDir, claimUID string) string {
	return filepath.Join(cdiDir, fmt.Sprintf("metal-virtio-%s.json", SanitizeClaimID(claimUID)))
}

// WriteCDISpec atomically writes the CDI JSON spec for claimUID under cdiDir.
func WriteCDISpec(cdiDir, driverName, claimUID, renderNode string, env []string, renderGID *uint32) (string, error) {
	if err := os.MkdirAll(cdiDir, 0o755); err != nil {
		return "", fmt.Errorf("create CDI directory %s: %w", cdiDir, err)
	}
	edits := CDIContainerEdits{
		Env: env,
		DeviceNodes: []CDIDeviceNode{
			{
				Path:        renderNode,
				HostPath:    renderNode,
				Permissions: "rw",
			},
		},
	}
	if renderGID != nil {
		edits.AdditionalGids = []uint32{*renderGID}
	}

	devName := "claim-" + SanitizeClaimID(claimUID)
	spec := CDISpec{
		Version: cdiSpecVersion,
		Kind:    driverName + "/gpu",
		Devices: []CDIDevice{
			{
				Name:           devName,
				ContainerEdits: edits,
			},
		},
	}
	data, err := json.MarshalIndent(spec, "", "  ")
	if err != nil {
		return "", fmt.Errorf("marshal CDI spec: %w", err)
	}
	data = append(data, '\n')

	dst := CDISpecPath(cdiDir, claimUID)
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return "", fmt.Errorf("write temp CDI spec %s: %w", tmp, err)
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
		return "", fmt.Errorf("rename CDI spec %s: %w", dst, err)
	}
	return CDIDeviceID(driverName, claimUID), nil
}

// RemoveCDISpec removes the CDI spec file for claimUID if it exists.
func RemoveCDISpec(cdiDir, claimUID string) error {
	path := CDISpecPath(cdiDir, claimUID)
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove CDI spec %s: %w", path, err)
	}
	return nil
}
