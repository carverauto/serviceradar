//go:build !tinygo

package main

import "sync"

type nativeTargetPageHandler func(request, response []byte) int32

var (
	nativeTargetPageMu        sync.RWMutex
	nativeTargetPageHandlerFn nativeTargetPageHandler
)

func setNativeTargetPageHandler(fn nativeTargetPageHandler) func() {
	nativeTargetPageMu.Lock()
	prev := nativeTargetPageHandlerFn
	nativeTargetPageHandlerFn = fn
	nativeTargetPageMu.Unlock()
	return func() {
		nativeTargetPageMu.Lock()
		nativeTargetPageHandlerFn = prev
		nativeTargetPageMu.Unlock()
	}
}

func callHostGetTargetPage(request, response []byte) int32 {
	nativeTargetPageMu.RLock()
	fn := nativeTargetPageHandlerFn
	nativeTargetPageMu.RUnlock()
	if fn != nil {
		return fn(request, response)
	}
	return targetPageErrNotFound
}
