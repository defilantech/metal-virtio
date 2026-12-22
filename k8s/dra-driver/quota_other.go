//go:build !linux

package main

import "fmt"

// NewQuotaClient is only implemented on Linux where /dev/dri/renderD* exists.
func NewQuotaClient(renderNode string, _ [32]byte) (QuotaClient, error) {
	return nil, fmt.Errorf("NewQuotaClient(%s) is only supported on Linux", renderNode)
}
