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

	"github.com/tetratelabs/wazero/api"
)

const (
	pluginHTTPBatchMaxItems           = 128
	pluginHTTPBatchDefaultConcurrency = 32
	pluginHTTPBatchMaxConcurrency     = 128
)

type httpBatchRequestPayload struct {
	Requests       []httpRequestPayload `json:"requests"`
	MaxConcurrency int                  `json:"max_concurrency,omitempty"`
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
	results := make([]httpBatchItemResponse, len(batchReq.Requests))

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
				itemReq := batchReq.Requests[idx]
				// status_body is a single-request raw-buffer wire format; batch
				// items always serialize structured httpResponsePayload entries.
				if strings.EqualFold(strings.TrimSpace(itemReq.ResponseMode), "status_body") {
					itemReq.ResponseMode = ""
				}

				respPayload, rawBody, errCode := e.executePluginHTTPRequest(ctx, itemReq)
				clear(rawBody)
				if errCode != 0 {
					results[idx] = httpBatchItemResponse{
						OK:        false,
						ErrorCode: errCode,
						Error:     pluginHTTPErrorString(errCode),
					}
					continue
				}
				respCopy := respPayload
				results[idx] = httpBatchItemResponse{
					OK:       true,
					Response: &respCopy,
				}
			}
		}()
	}
	wg.Wait()

	responseBytes, err := json.Marshal(httpBatchResponsePayload{Results: results})
	if err != nil {
		return pluginErrInternal
	}
	if len(responseBytes) > int(respLen) || len(responseBytes) > pluginMaxPayloadBytes {
		return pluginErrTooLarge
	}
	if !writeMemory(mod, respPtr, responseBytes) {
		return pluginErrInvalid
	}

	return int32(len(responseBytes))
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

func pluginHTTPErrorString(code int32) string {
	switch code {
	case pluginErrInvalid:
		return "invalid_request"
	case pluginErrDenied:
		return "denied"
	case pluginErrTooLarge:
		return "too_large"
	case pluginErrNotFound:
		return "not_found"
	case pluginErrTimeout:
		return "timeout"
	case pluginErrBadHandle:
		return "bad_handle"
	default:
		return "internal_error"
	}
}
