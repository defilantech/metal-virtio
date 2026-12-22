package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
)

const (
	mtlvCapsetID      = 24
	mtlvCapsetVersion = 2
	mtlvMagic         = 0x4D544C56 // 'MTLV'
	mtlvMaxFamilies   = 32
	mtlvCapsSize      = 320
)

// Caps holds the parsed mtlv_caps payload advertised by the Metal virtio-gpu device.
type Caps struct {
	Magic                        uint32
	Version                      uint32
	ShmSize                      uint64
	HostPageSize                 uint32
	MaxBufferBindings            uint32
	Name                         string
	MaxBufferLength              uint64
	RecommendedMaxWorkingSetSize uint64
	MaxThreadgroupMemoryLength   uint64
	HasUnifiedMemory             bool
	Location                     uint32
	Families                     []int32
}

// ParseCaps decodes a 320-byte mtlv_caps structure (matching poc/mtlv/mtlv_proto.h).
func ParseCaps(raw []byte) (Caps, error) {
	if len(raw) < mtlvCapsSize {
		return Caps{}, fmt.Errorf("mtlv_caps too short: got %d bytes, want %d", len(raw), mtlvCapsSize)
	}
	le := binary.LittleEndian

	var c Caps
	c.Magic = le.Uint32(raw[0:4])
	c.Version = le.Uint32(raw[4:8])
	if c.Magic != mtlvMagic {
		return Caps{}, fmt.Errorf("unexpected mtlv_caps magic 0x%08x (want 0x%08x)", c.Magic, mtlvMagic)
	}
	if c.Version != mtlvCapsetVersion {
		return Caps{}, fmt.Errorf("unsupported mtlv_caps version %d (want %d)", c.Version, mtlvCapsetVersion)
	}

	c.ShmSize = le.Uint64(raw[8:16])
	c.HostPageSize = le.Uint32(raw[16:20])
	c.MaxBufferBindings = le.Uint32(raw[20:24])

	nameField := raw[24:152]
	if nul := bytes.IndexByte(nameField, 0); nul >= 0 {
		nameField = nameField[:nul]
	}
	c.Name = string(nameField)

	c.MaxBufferLength = le.Uint64(raw[152:160])
	c.RecommendedMaxWorkingSetSize = le.Uint64(raw[160:168])
	c.MaxThreadgroupMemoryLength = le.Uint64(raw[168:176])
	c.HasUnifiedMemory = le.Uint32(raw[176:180]) != 0
	c.Location = le.Uint32(raw[180:184])

	nFamilies := le.Uint32(raw[184:188])
	if nFamilies > mtlvMaxFamilies {
		return Caps{}, fmt.Errorf("invalid mtlv_caps family count %d (max %d)", nFamilies, mtlvMaxFamilies)
	}
	if nFamilies > 0 {
		c.Families = make([]int32, nFamilies)
		for i := uint32(0); i < nFamilies; i++ {
			off := 188 + int(i)*4
			c.Families[i] = int32(le.Uint32(raw[off : off+4]))
		}
	}

	if c.ShmSize == 0 {
		return Caps{}, fmt.Errorf("mtlv_caps reports zero shared-memory aperture")
	}
	if c.HostPageSize == 0 {
		return Caps{}, fmt.Errorf("mtlv_caps reports zero host page size")
	}
	if c.RecommendedMaxWorkingSetSize == 0 {
		return Caps{}, fmt.Errorf("mtlv_caps reports zero working set size")
	}
	return c, nil
}
