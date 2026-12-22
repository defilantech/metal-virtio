//go:build linux

package main

import (
	"fmt"
	"runtime"
	"unsafe"

	"golang.org/x/sys/unix"
)

const (
	iocWrite = 1
	iocRead  = 2
	iocRDWR  = iocRead | iocWrite

	drmCommandBase = 0x40
	drmType        = 'd'

	drmGemClose               = 0x09
	drmVirtgpuMap             = 0x01
	drmVirtgpuExecbuffer      = 0x02
	drmVirtgpuGetparam        = 0x03
	drmVirtgpuGetCaps         = 0x09
	drmVirtgpuResourceBlob    = 0x0a
	drmVirtgpuContextInit     = 0x0b
	virtgpuParamResourceBlob  = 3
	virtgpuParamContextInit   = 6
	virtgpuBlobMemHost3D      = 0x0002
	virtgpuBlobFlagMappable   = 0x0001
	virtgpuCtxParamCapsetID   = 0x0001
	virtgpuCtxParamNumRings   = 0x0002
	virtgpuExecbufFenceFDOut  = 0x02
	virtgpuExecbufRingIdx     = 0x04
)

func drmIOC(dir, nr, size uintptr) uintptr {
	return (dir << 30) | (size << 16) | (drmType << 8) | nr
}

type drmGemCloseReq struct {
	Handle uint32
	Pad    uint32
}

type drmVirtgpuGetparamReq struct {
	Param uint64
	Value uint64
}

type drmVirtgpuGetCapsReq struct {
	CapSetID  uint32
	CapSetVer uint32
	Addr      uint64
	Size      uint32
	Pad       uint32
}

type drmVirtgpuContextSetParam struct {
	Param uint64
	Value uint64
}

type drmVirtgpuContextInitReq struct {
	NumParams    uint32
	Pad          uint32
	CtxSetParams uint64
}

type drmVirtgpuResourceCreateBlobReq struct {
	BlobMem   uint32
	BlobFlags uint32
	BOHandle  uint32
	ResHandle uint32
	Size      uint64
	Pad       uint32
	CmdSize   uint32
	Cmd       uint64
	BlobID    uint64
}

type drmVirtgpuMapReq struct {
	Offset uint64
	Handle uint32
	Pad    uint32
}

type drmVirtgpuExecbufferReq struct {
	Flags          uint32
	Size           uint32
	Command        uint64
	BOHandles      uint64
	NumBOHandles   uint32
	FenceFD        int32
	RingIdx        uint32
	SyncobjStride  uint32
	NumInSyncobjs  uint32
	NumOutSyncobjs uint32
	InSyncobjs     uint64
	OutSyncobjs    uint64
}

var (
	ioctlGemClose           = drmIOC(iocWrite, drmGemClose, unsafe.Sizeof(drmGemCloseReq{}))
	ioctlVirtgpuMap         = drmIOC(iocRDWR, drmCommandBase+drmVirtgpuMap, unsafe.Sizeof(drmVirtgpuMapReq{}))
	ioctlVirtgpuExecbuffer  = drmIOC(iocRDWR, drmCommandBase+drmVirtgpuExecbuffer, unsafe.Sizeof(drmVirtgpuExecbufferReq{}))
	ioctlVirtgpuGetparam    = drmIOC(iocRDWR, drmCommandBase+drmVirtgpuGetparam, unsafe.Sizeof(drmVirtgpuGetparamReq{}))
	ioctlVirtgpuGetCaps     = drmIOC(iocRDWR, drmCommandBase+drmVirtgpuGetCaps, unsafe.Sizeof(drmVirtgpuGetCapsReq{}))
	ioctlVirtgpuCreateBlob  = drmIOC(iocRDWR, drmCommandBase+drmVirtgpuResourceBlob, unsafe.Sizeof(drmVirtgpuResourceCreateBlobReq{}))
	ioctlVirtgpuContextInit = drmIOC(iocRDWR, drmCommandBase+drmVirtgpuContextInit, unsafe.Sizeof(drmVirtgpuContextInitReq{}))
)

func drmIoctl(fd int, req uintptr, arg unsafe.Pointer) error {
	for {
		_, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), req, uintptr(arg))
		if errno == 0 {
			return nil
		}
		if errno == unix.EINTR || errno == unix.EAGAIN {
			continue
		}
		return errno
	}
}

func virtgpuGetParam(fd int, param uint64) (int64, error) {
	var val int32
	req := drmVirtgpuGetparamReq{
		Param: param,
		Value: uint64(uintptr(unsafe.Pointer(&val))),
	}
	err := drmIoctl(fd, ioctlVirtgpuGetparam, unsafe.Pointer(&req))
	runtime.KeepAlive(&val)
	if err != nil {
		return 0, err
	}
	return int64(val), nil
}

// ProbeCaps opens renderNode and queries the Metal virtio-gpu capset (capset 24, v2).
func ProbeCaps(renderNode string) (Caps, error) {
	fd, err := unix.Open(renderNode, unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return Caps{}, fmt.Errorf("open %s: %w", renderNode, err)
	}
	defer unix.Close(fd)

	ctxInit, err := virtgpuGetParam(fd, virtgpuParamContextInit)
	if err != nil || ctxInit != 1 {
		return Caps{}, fmt.Errorf("virtio-gpu CONTEXT_INIT not supported on %s (val=%d, err=%v)", renderNode, ctxInit, err)
	}
	resBlob, err := virtgpuGetParam(fd, virtgpuParamResourceBlob)
	if err != nil || resBlob != 1 {
		return Caps{}, fmt.Errorf("virtio-gpu RESOURCE_BLOB not supported on %s (val=%d, err=%v)", renderNode, resBlob, err)
	}

	buf := make([]byte, mtlvCapsSize)
	req := drmVirtgpuGetCapsReq{
		CapSetID:  mtlvCapsetID,
		CapSetVer: mtlvCapsetVersion,
		Addr:      uint64(uintptr(unsafe.Pointer(&buf[0]))),
		Size:      uint32(len(buf)),
	}
	err = drmIoctl(fd, ioctlVirtgpuGetCaps, unsafe.Pointer(&req))
	runtime.KeepAlive(buf)
	if err != nil {
		return Caps{}, fmt.Errorf("DRM_IOCTL_VIRTGPU_GET_CAPS on %s: %w", renderNode, err)
	}
	return ParseCaps(buf)
}
