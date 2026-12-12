package main

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"os"
	"strings"
)

const (
	mtlvRingQuery     = 1
	mtlvOpSetup       = 1
	mtlvOpQuotaGrant  = 11
	mtlvOpQuotaRevoke = 12
	mtlvOpQuotaAttach = 13

	mtlvReplyHeaderSize = 16
	mtlvAdminBlobSize   = 16384 // fits inside host unattachedBootstrap cap (2 blobs, 8 MiB)
)

// QuotaGrant describes a host-enforced per-pod GPU quota group.
type QuotaGrant struct {
	Token            [32]byte
	MaxBytes         uint64
	MaxApertureBytes uint64
	MaxBlobs         uint32
	MaxContexts      uint32
}

// QuotaClient issues and revokes host-enforced pod quota grants over the virtio-gpu device.
type QuotaClient interface {
	Grant(g QuotaGrant) error
	Revoke(token [32]byte) error
	Close() error
}

// LoadAdminKey reads a 32-byte raw or 64-character hex quota admin key from path.
func LoadAdminKey(path string) ([32]byte, error) {
	var key [32]byte
	raw, err := os.ReadFile(path)
	if err != nil {
		return key, fmt.Errorf("read quota admin key %s: %w", path, err)
	}
	if len(raw) == 32 {
		copy(key[:], raw)
	} else {
		trimmed := strings.TrimSpace(string(raw))
		if len(trimmed) != 64 {
			return key, fmt.Errorf("quota admin key %s must be 32 raw bytes or 64 hex characters (got %d bytes)", path, len(raw))
		}
		decoded, err := hex.DecodeString(trimmed)
		if err != nil {
			return key, fmt.Errorf("quota admin key %s has invalid hex: %w", path, err)
		}
		copy(key[:], decoded)
	}
	allZero := true
	for _, b := range key {
		if b != 0 {
			allZero = false
			break
		}
	}
	if allZero {
		return key, fmt.Errorf("quota admin key %s must not be all zeros", path)
	}
	return key, nil
}

// EncodeSetupRecord builds an MTLV_OP_SETUP ring-1 query record.
func EncodeSetupRecord(seq, replyRes, statusRes uint32) []byte {
	buf := make([]byte, 20)
	le := binary.LittleEndian
	le.PutUint32(buf[0:4], mtlvOpSetup)
	le.PutUint32(buf[4:8], uint32(len(buf)))
	le.PutUint32(buf[8:12], seq)
	le.PutUint32(buf[12:16], replyRes)
	le.PutUint32(buf[16:20], statusRes)
	return buf
}

// EncodeQuotaGrantRecord builds an MTLV_OP_QUOTA_GRANT ring-1 query record.
// Layout: u32 op, u32 len(100), u32 seq, admin_key[32], token[32], u64 max_bytes, u64 max_aperture, u32 max_blobs, u32 max_ctxs.
func EncodeQuotaGrantRecord(seq uint32, adminKey [32]byte, g QuotaGrant) []byte {
	buf := make([]byte, 100)
	le := binary.LittleEndian
	le.PutUint32(buf[0:4], mtlvOpQuotaGrant)
	le.PutUint32(buf[4:8], uint32(len(buf)))
	le.PutUint32(buf[8:12], seq)
	copy(buf[12:44], adminKey[:])
	copy(buf[44:76], g.Token[:])
	le.PutUint64(buf[76:84], g.MaxBytes)
	le.PutUint64(buf[84:92], g.MaxApertureBytes)
	le.PutUint32(buf[92:96], g.MaxBlobs)
	le.PutUint32(buf[96:100], g.MaxContexts)
	return buf
}

// EncodeQuotaRevokeRecord builds an MTLV_OP_QUOTA_REVOKE ring-1 query record.
// Layout: u32 op, u32 len(76), u32 seq, admin_key[32], token[32].
func EncodeQuotaRevokeRecord(seq uint32, adminKey [32]byte, token [32]byte) []byte {
	buf := make([]byte, 76)
	le := binary.LittleEndian
	le.PutUint32(buf[0:4], mtlvOpQuotaRevoke)
	le.PutUint32(buf[4:8], uint32(len(buf)))
	le.PutUint32(buf[8:12], seq)
	copy(buf[12:44], adminKey[:])
	copy(buf[44:76], token[:])
	return buf
}

// ParseReplyHeader decodes a ring-1 mtlv_reply header and its payload slice.
func ParseReplyHeader(raw []byte) (seq uint32, errCode int32, payload []byte, err error) {
	if len(raw) < mtlvReplyHeaderSize {
		return 0, 0, nil, fmt.Errorf("reply blob too small: %d bytes", len(raw))
	}
	le := binary.LittleEndian
	seq = le.Uint32(raw[0:4])
	errCode = int32(le.Uint32(raw[4:8]))
	n := le.Uint32(raw[8:12])
	maxPayload := uint32(len(raw) - mtlvReplyHeaderSize)
	if n > maxPayload {
		n = maxPayload
	}
	return seq, errCode, raw[mtlvReplyHeaderSize : mtlvReplyHeaderSize+n], nil
}

func replyErrorMessage(payload []byte) string {
	if nul := bytes.IndexByte(payload, 0); nul >= 0 {
		payload = payload[:nul]
	}
	msg := strings.TrimSpace(string(payload))
	if msg == "" {
		return "unknown host error"
	}
	return msg
}
