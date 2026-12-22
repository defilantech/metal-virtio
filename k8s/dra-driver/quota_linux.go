//go:build linux

package main

import (
	"fmt"
	"runtime"
	"sync"
	"unsafe"

	"golang.org/x/sys/unix"
)

type drmBlob struct {
	bo   uint32
	res  uint32
	data []byte
}

type drmQuotaClient struct {
	mu       sync.Mutex
	fd       int
	adminKey [32]byte
	reply    drmBlob
	status   drmBlob
	nextSeq  uint32
	nextBlob uint64
	closed   bool
}

// NewQuotaClient opens an unattached admin DRM context on renderNode for issuing
// MTLV_OP_QUOTA_GRANT and MTLV_OP_QUOTA_REVOKE calls authenticated with adminKey.
func NewQuotaClient(renderNode string, adminKey [32]byte) (QuotaClient, error) {
	fd, err := unix.Open(renderNode, unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", renderNode, err)
	}

	c := &drmQuotaClient{
		fd:       fd,
		adminKey: adminKey,
	}

	params := []drmVirtgpuContextSetParam{
		{Param: virtgpuCtxParamCapsetID, Value: mtlvCapsetID},
		{Param: virtgpuCtxParamNumRings, Value: 2},
	}
	ci := drmVirtgpuContextInitReq{
		NumParams:    uint32(len(params)),
		CtxSetParams: uint64(uintptr(unsafe.Pointer(&params[0]))),
	}
	err = drmIoctl(fd, ioctlVirtgpuContextInit, unsafe.Pointer(&ci))
	runtime.KeepAlive(params)
	if err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("DRM_IOCTL_VIRTGPU_CONTEXT_INIT on %s: %w", renderNode, err)
	}

	if err := c.createMappedBlob(mtlvAdminBlobSize, &c.reply); err != nil {
		c.Close()
		return nil, fmt.Errorf("create reply blob: %w", err)
	}
	if err := c.createMappedBlob(mtlvAdminBlobSize, &c.status); err != nil {
		c.Close()
		return nil, fmt.Errorf("create status blob: %w", err)
	}

	seq := c.allocSeq()
	if err := c.queryLocked(seq, EncodeSetupRecord(seq, c.reply.res, c.status.res)); err != nil {
		c.Close()
		return nil, fmt.Errorf("MTLV_OP_SETUP: %w", err)
	}
	return c, nil
}

func (c *drmQuotaClient) allocSeq() uint32 {
	c.nextSeq++
	return c.nextSeq
}

func (c *drmQuotaClient) createMappedBlob(size uint64, out *drmBlob) error {
	c.nextBlob++
	rc := drmVirtgpuResourceCreateBlobReq{
		BlobMem:   virtgpuBlobMemHost3D,
		BlobFlags: virtgpuBlobFlagMappable,
		Size:      size,
		BlobID:    c.nextBlob,
	}
	if err := drmIoctl(c.fd, ioctlVirtgpuCreateBlob, unsafe.Pointer(&rc)); err != nil {
		return err
	}
	out.bo = rc.BOHandle
	out.res = rc.ResHandle

	mp := drmVirtgpuMapReq{Handle: rc.BOHandle}
	if err := drmIoctl(c.fd, ioctlVirtgpuMap, unsafe.Pointer(&mp)); err != nil {
		c.freeBlob(out)
		return err
	}
	data, err := unix.Mmap(c.fd, int64(mp.Offset), int(size), unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
	if err != nil {
		c.freeBlob(out)
		return err
	}
	out.data = data
	return nil
}

func (c *drmQuotaClient) freeBlob(b *drmBlob) {
	if b.data != nil {
		_ = unix.Munmap(b.data)
		b.data = nil
	}
	if b.bo != 0 {
		gc := drmGemCloseReq{Handle: b.bo}
		_ = drmIoctl(c.fd, ioctlGemClose, unsafe.Pointer(&gc))
		b.bo = 0
		b.res = 0
	}
}

func (c *drmQuotaClient) queryLocked(seq uint32, cmd []byte) error {
	eb := drmVirtgpuExecbufferReq{
		Flags:   virtgpuExecbufFenceFDOut | virtgpuExecbufRingIdx,
		Size:    uint32(len(cmd)),
		Command: uint64(uintptr(unsafe.Pointer(&cmd[0]))),
		FenceFD: -1,
		RingIdx: mtlvRingQuery,
	}
	err := drmIoctl(c.fd, ioctlVirtgpuExecbuffer, unsafe.Pointer(&eb))
	runtime.KeepAlive(cmd)
	if err != nil {
		return fmt.Errorf("execbuffer: %w", err)
	}
	if eb.FenceFD >= 0 {
		defer unix.Close(int(eb.FenceFD))
		pfd := []unix.PollFd{{Fd: eb.FenceFD, Events: unix.POLLIN}}
		for {
			_, err := unix.Poll(pfd, -1)
			if err == unix.EINTR {
				continue
			}
			if err != nil {
				return fmt.Errorf("poll fence: %w", err)
			}
			break
		}
	}

	gotSeq, errCode, payload, err := ParseReplyHeader(c.reply.data)
	if err != nil {
		return err
	}
	if gotSeq != seq {
		return fmt.Errorf("reply seq mismatch: got %d, want %d", gotSeq, seq)
	}
	if errCode != 0 {
		return fmt.Errorf("host refused query (err=%d): %s", errCode, replyErrorMessage(payload))
	}
	return nil
}

func (c *drmQuotaClient) Grant(g QuotaGrant) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return fmt.Errorf("quota client is closed")
	}
	seq := c.allocSeq()
	return c.queryLocked(seq, EncodeQuotaGrantRecord(seq, c.adminKey, g))
}

func (c *drmQuotaClient) Revoke(token [32]byte) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return fmt.Errorf("quota client is closed")
	}
	seq := c.allocSeq()
	return c.queryLocked(seq, EncodeQuotaRevokeRecord(seq, c.adminKey, token))
}

func (c *drmQuotaClient) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return nil
	}
	c.closed = true
	c.freeBlob(&c.reply)
	c.freeBlob(&c.status)
	if c.fd >= 0 {
		err := unix.Close(c.fd)
		c.fd = -1
		return err
	}
	return nil
}
