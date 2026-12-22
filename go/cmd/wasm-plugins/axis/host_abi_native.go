//go:build !tinygo

package main

// nativeHostABIHooks allows native `go test` suites (which run outside wazero)
// to supply host implementations for get_target_page, http_request_batch, and
// emit_inventory_batch. When nil, each hook returns hostErrNotFound (-4) so
// legacy fallback behavior is exercised automatically.
type nativeHostABIHooks struct {
	getTargetPage      func(request, response []byte) int32
	httpRequestBatch   func(request, response []byte) int32
	emitInventoryBatch func(payload []byte) int32
}

var activeNativeHostABI *nativeHostABIHooks

func callHostGetTargetPage(request, response []byte) int32 {
	if activeNativeHostABI != nil && activeNativeHostABI.getTargetPage != nil {
		return activeNativeHostABI.getTargetPage(request, response)
	}
	return hostErrCodeNotFound
}

func callHostHTTPRequestBatch(request, response []byte) int32 {
	if activeNativeHostABI != nil && activeNativeHostABI.httpRequestBatch != nil {
		return activeNativeHostABI.httpRequestBatch(request, response)
	}
	return hostErrCodeNotFound
}

func callHostEmitInventoryBatch(payload []byte) int32 {
	if activeNativeHostABI != nil && activeNativeHostABI.emitInventoryBatch != nil {
		return activeNativeHostABI.emitInventoryBatch(payload)
	}
	return hostErrCodeNotFound
}
