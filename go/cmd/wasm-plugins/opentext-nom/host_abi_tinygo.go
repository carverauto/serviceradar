//go:build tinygo

package main

import "unsafe"

//go:wasmimport env get_target_page
func hostGetTargetPage(reqPtr, reqLen, respPtr, respLen uint32) int32

func callHostGetTargetPage(request, response []byte) int32 {
	return hostGetTargetPage(
		bytesPtr(request),
		uint32(len(request)),
		bytesPtr(response),
		uint32(len(response)),
	)
}

func bytesPtr(data []byte) uint32 {
	if len(data) == 0 {
		return 0
	}
	return uint32(uintptr(unsafe.Pointer(&data[0])))
}
