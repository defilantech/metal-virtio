//go:build !linux

package main

import "fmt"

// ProbeCaps is only implemented on Linux where /dev/dri/renderD* exists.
func ProbeCaps(renderNode string) (Caps, error) {
	return Caps{}, fmt.Errorf("ProbeCaps(%s) is only supported on Linux", renderNode)
}
