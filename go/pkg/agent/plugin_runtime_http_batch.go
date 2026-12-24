/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package agent

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tetratelabs/wazero/api"
)

const (
	pluginHTTPBatchMaxItems           = 128
	pluginHTTPBatchDefaultConcurrency = 32
	pluginHTTPBatchMaxConcurrency     = 128
	// Reserve headroom before the parent plugin execution deadline so a single
	// unreachable target inside a batch returns a per-item timeout error to the
	// WASI guest instead of letting the run context kill the module before
	// submit_result can execute.
	pluginHTTPBatchSubmitHeadroom = 3 * time.Second
	pluginHTTPBatchMinItemTimeout = 250 * time.Millisecond
)

type httpBatchRequestPayload struct {
	Requests       []json.RawMessage `json:"requests"`
	MaxConcurrency int               `json:"max_concurrency,omitempty"`
}

type httpBatchItemResponse struct {
	OK        bool                 `json:"ok"`
	ErrorCode int32                `json:"error_code,omitempty"`
	Error     string               `json:"error,omitempty"`
	Response  *httpResponsePayload `json:"response,omitempty"`
}

type httpBatchResponsePayload struct {
	Results []httpBatchItemResponse `json:"results"`
}

const (
	pluginHTTPBatchResponsePrefix = `{"results":[`
	pluginHTTPBatchResponseSuffix = `]}`
)

func (e *pluginExecution) hostHTTPRequestBatch(
	ctx context.Context,
	mod api.Module,
	reqPtr, reqLen, respPtr, respLen uint32,
) int32 {
	if !e.hasCapability(pluginCapabilityHTTPRequestBatch) {
		return pluginErrDenied
	}

	reqBytes, ok := readMemory(mod, reqPtr, reqLen)
	if !ok {
		return pluginErrInvalid
	}
	if len(reqBytes) > pluginMaxPayloadBytes {
		return pluginErrTooLarge
	}

	var batchReq httpBatchRequestPayload
	if err := json.Unmarshal(reqBytes, &batchReq); err != nil {
		return pluginErrInvalid
	}
	if len(batchReq.Requests) == 0 || len(batchReq.Requests) > pluginHTTPBatchMaxItems {
		return pluginErrInvalid
	}

	concurrency := clampPluginHTTPBatchConcurrency(batchReq.MaxConcurrency, len(batchReq.Requests))
	encoded := make([][]byte, len(batchReq.Requests))

	budget := int64(respLen) - int64(len(pluginHTTPBatchResponsePrefix)+len(pluginHTTPBatchResponseSuffix)) + 1
	var used atomic.Int64
	var abortCode atomic.Int32

	jobs := make(chan int, len(batchReq.Requests))
	for i := range batchReq.Requests {
		jobs <- i
	}
	close(jobs)

	var wg sync.WaitGroup
	wg.Add(concurrency)
	for range concurrency {
		go func() {
			defer wg.Done()
			for idx := range jobs {
				if abortCode.Load() != 0 {
					continue
				}
				itemBytes, err := json.Marshal(e.executePluginHTTPBatchItem(ctx, batchReq.Requests[idx]))
				if err != nil {
					abortCode.CompareAndSwap(0, pluginErrInternal)
					continue
				}
				if used.Add(int64(len(itemBytes))+1) > budget {
					abortCode.CompareAndSwap(0, pluginErrTooLarge)
					continue
				}
				encoded[idx] = itemBytes
			}
		}()
	}
	wg.Wait()

	if code := abortCode.Load(); code != 0 {
		return code
	}

	responseBytes := make([]byte, 0, int(used.Load())+len(pluginHTTPBatchResponsePrefix)+len(pluginHTTPBatchResponseSuffix))
	responseBytes = append(responseBytes, pluginHTTPBatchResponsePrefix...)
	for i, itemBytes := range encoded {
		if i > 0 {
			responseBytes = append(responseBytes, ',')
		}
		responseBytes = append(responseBytes, itemBytes...)
	}
	responseBytes = append(responseBytes, pluginHTTPBatchResponseSuffix...)

	if len(responseBytes) > int(respLen) {
		return pluginErrTooLarge
	}
	if !writeMemory(mod, respPtr, responseBytes) {
		return pluginErrInvalid
	}

	return int32(len(responseBytes))
}

func (e *pluginExecution) executePluginHTTPBatchItem(ctx context.Context, rawReq json.RawMessage) httpBatchItemResponse {
	var itemReq httpRequestPayload
	if err := json.Unmarshal(rawReq, &itemReq); err != nil {
		return pluginHTTPBatchItemFailure(pluginErrInvalid)
	}
	// status_body is a single-request raw-buffer wire format; batch items
	// always serialize structured httpResponsePayload entries.
	if strings.EqualFold(strings.TrimSpace(itemReq.ResponseMode), "status_body") {
		itemReq.ResponseMode = ""
	}

	itemReq.TimeoutMS = boundPluginHTTPBatchItemTimeoutMS(ctx, itemReq.TimeoutMS)

	respPayload, rawBody, errCode := e.executePluginHTTPRequest(ctx, itemReq)
	clear(rawBody)
	if errCode != 0 {
		return pluginHTTPBatchItemFailure(errCode)
	}
	return httpBatchItemResponse{OK: true, Response: &respPayload}
}

func pluginHTTPBatchItemFailure(code int32) httpBatchItemResponse {
	return httpBatchItemResponse{ErrorCode: code, Error: pluginHTTPErrorString(code)}
}

func clampPluginHTTPBatchConcurrency(requested, itemCount int) int {
	concurrency := requested
	if concurrency <= 0 {
		concurrency = pluginHTTPBatchDefaultConcurrency
	}
	if concurrency > pluginHTTPBatchMaxConcurrency {
		concurrency = pluginHTTPBatchMaxConcurrency
	}
	if itemCount > 0 && concurrency > itemCount {
		concurrency = itemCount
	}
	if concurrency < 1 {
		concurrency = 1
	}
	return concurrency
}

func boundPluginHTTPBatchItemTimeoutMS(ctx context.Context, requestedMS int) int {
	deadline, ok := ctx.Deadline()
	if !ok {
		return requestedMS
	}

	remaining := time.Until(deadline)
	if remaining <= 0 {
		return requestedMS
	}

	maxItem := remaining - pluginHTTPBatchSubmitHeadroom
	if maxItem < pluginHTTPBatchMinItemTimeout {
		// Short test/run deadlines still reserve half the remaining window when
		// enough budget exists for a real HTTP call.
		maxItem = remaining / 2
	}
	if maxItem < pluginHTTPBatchMinItemTimeout {
		return requestedMS
	}

	effective := pluginDefaultHTTPTimeout
	if requestedMS > 0 {
		effective = time.Duration(requestedMS) * time.Millisecond
	}
	if effective > maxItem {
		return int(maxItem.Milliseconds())
	}
	return requestedMS
}

func pluginHTTPErrorString(code int32) string {
	switch code {
	case pluginErrInvalid:
		return "invalid_request"
	case pluginErrDenied:
		return "denied"
	case pluginErrTooLarge:
		return "too_large"
	case pluginErrTimeout:
		return "timeout"
	default:
		return "internal_error"
	}
}
