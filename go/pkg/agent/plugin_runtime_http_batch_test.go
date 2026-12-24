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
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/tetratelabs/wazero/api"
)

type pluginHTTPBatchTestRequest struct {
	Requests       []any `json:"requests"`
	MaxConcurrency int   `json:"max_concurrency,omitempty"`
}

func callPluginHostHTTPBatch(
	t *testing.T,
	exec *pluginExecution,
	mod api.Module,
	req pluginHTTPBatchTestRequest,
) (int32, *httpBatchResponsePayload) {
	t.Helper()
	return callPluginHostHTTPBatchWithRespLen(t, exec, mod, req, 256*1024)
}

func callPluginHostHTTPBatchWithRespLen(
	t *testing.T,
	exec *pluginExecution,
	mod api.Module,
	req pluginHTTPBatchTestRequest,
	respLen uint32,
) (int32, *httpBatchResponsePayload) {
	t.Helper()

	rawReq, err := json.Marshal(req)
	require.NoError(t, err)

	const (
		reqPtr  = uint32(0)
		respPtr = uint32(64 * 1024)
	)
	require.Less(t, len(rawReq), int(respPtr), "batch request overlaps response buffer")
	require.True(t, mod.Memory().Write(reqPtr, rawReq), "write batch request")

	n := exec.hostHTTPRequestBatch(t.Context(), mod, reqPtr, uint32(len(rawReq)), respPtr, respLen)
	if n <= 0 {
		return n, nil
	}
	rawResp, ok := mod.Memory().Read(respPtr, uint32(n))
	require.True(t, ok, "read batch response")

	var out httpBatchResponsePayload
	require.NoError(t, json.Unmarshal(rawResp, &out))
	return n, &out
}

func newPluginHTTPBatchTestServerExecution(
	t *testing.T,
	handler http.HandlerFunc,
	memoryPages uint32,
) (*httptest.Server, *pluginExecution, api.Module) {
	t.Helper()

	srv := httptest.NewServer(handler)
	t.Cleanup(srv.Close)

	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{
		AllowedDomains: []string{"127.0.0.1"},
		AllowedPorts:   []int{serverPortFromURL(t, srv.URL)},
	}, memoryPages)
	exec.assignment.Capabilities[pluginCapabilityHTTPRequestBatch] = true
	return srv, exec, mod
}

func TestHostHTTPRequestBatchRequiresCapability(t *testing.T) {
	t.Parallel()

	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	// Default helper grants only http_request, not http_request_batch.
	code, _ := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{
		Requests: []any{httpRequestPayload{Method: http.MethodGet, URL: "http://127.0.0.1:80/ping"}},
	})
	assert.Equal(t, pluginErrDenied, code)
}

func TestHostHTTPRequestBatchRunsConcurrentlyWithBoundedWorkers(t *testing.T) {
	t.Parallel()

	var inFlight atomic.Int32
	var maxInFlight atomic.Int32

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		cur := inFlight.Add(1)
		for {
			prev := maxInFlight.Load()
			if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
				break
			}
		}
		defer inFlight.Add(-1)

		time.Sleep(40 * time.Millisecond)
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprintf(w, "ok:%s", r.URL.Path)
	}))
	defer srv.Close()

	port := serverPortFromURL(t, srv.URL)
	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{
		AllowedDomains: []string{"127.0.0.1"},
		AllowedPorts:   []int{port},
	}, 8)
	exec.assignment.Capabilities[pluginCapabilityHTTPRequestBatch] = true

	reqs := make([]any, 12)
	for i := range reqs {
		reqs[i] = httpRequestPayload{
			Method:    http.MethodGet,
			URL:       fmt.Sprintf("%s/cam/%d", srv.URL, i),
			TimeoutMS: 2000,
		}
	}

	code, resp := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{
		Requests:       reqs,
		MaxConcurrency: 4,
	})

	require.Positive(t, code)
	require.NotNil(t, resp)
	require.Len(t, resp.Results, 12)

	for i, item := range resp.Results {
		require.True(t, item.OK, "item %d failed: %+v", i, item)
		require.NotNil(t, item.Response)
		assert.Equal(t, http.StatusOK, item.Response.Status)
		body, err := base64.StdEncoding.DecodeString(item.Response.BodyBase64)
		require.NoError(t, err)
		assert.Equal(t, fmt.Sprintf("ok:/cam/%d", i), string(body))
	}

	// Peak in-flight shows overlap directly. Elapsed time does not: a loaded
	// runner can take longer than a sequential run on an idle one.
	assert.LessOrEqual(t, maxInFlight.Load(), int32(4))
	assert.GreaterOrEqual(t, maxInFlight.Load(), int32(2))
}

func TestHostHTTPRequestBatchIsolatesAllowlistAndTimeoutFailures(t *testing.T) {
	t.Parallel()

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/slow" {
			time.Sleep(250 * time.Millisecond)
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("healthy"))
	}))
	defer srv.Close()

	port := serverPortFromURL(t, srv.URL)
	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{
		AllowedDomains: []string{"127.0.0.1"},
		AllowedPorts:   []int{port},
	}, 8)
	exec.assignment.Capabilities[pluginCapabilityHTTPRequestBatch] = true

	code, resp := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{
		Requests: []any{
			httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/ok", TimeoutMS: 2000},
			httpRequestPayload{Method: http.MethodGet, URL: "http://198.51.100.20/forbidden", TimeoutMS: 2000},
			httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/slow", TimeoutMS: 50},
			httpRequestPayload{Method: http.MethodGet, URL: "://bad-url", TimeoutMS: 2000},
		},
		MaxConcurrency: 4,
	})

	require.Positive(t, code)
	require.NotNil(t, resp)
	require.Len(t, resp.Results, 4)

	assert.True(t, resp.Results[0].OK)
	require.NotNil(t, resp.Results[0].Response)
	assert.Equal(t, http.StatusOK, resp.Results[0].Response.Status)

	assert.False(t, resp.Results[1].OK)
	assert.Equal(t, pluginErrDenied, resp.Results[1].ErrorCode)
	assert.Equal(t, "denied", resp.Results[1].Error)

	assert.False(t, resp.Results[2].OK)
	assert.Equal(t, pluginErrTimeout, resp.Results[2].ErrorCode)
	assert.Equal(t, "timeout", resp.Results[2].Error)

	assert.False(t, resp.Results[3].OK)
	assert.Equal(t, pluginErrInvalid, resp.Results[3].ErrorCode)
}

func TestHostHTTPRequestBatchEnforcesPhaseOneItemLimit(t *testing.T) {
	t.Parallel()

	srv, exec, mod := newPluginHTTPBatchTestServerExecution(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}, 8)

	// Phase 1 contract: a batch carries at most 128 requests.
	batchOf := func(n int) []any {
		reqs := make([]any, n)
		for i := range reqs {
			reqs[i] = httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/ok", TimeoutMS: 2000}
		}
		return reqs
	}

	emptyCode, _ := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{Requests: []any{}})
	assert.Equal(t, pluginErrInvalid, emptyCode)

	code, resp := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{Requests: batchOf(128)})
	require.Positive(t, code)
	require.NotNil(t, resp)
	require.Len(t, resp.Results, 128)
	for i, item := range resp.Results {
		require.True(t, item.OK, "item %d failed: %+v", i, item)
	}

	overCode, _ := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{Requests: batchOf(129)})
	assert.Equal(t, pluginErrInvalid, overCode)
}

func TestHostHTTPRequestBatchIsolatesMalformedItems(t *testing.T) {
	t.Parallel()

	srv, exec, mod := newPluginHTTPBatchTestServerExecution(t, func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("healthy"))
	}, 8)

	code, resp := callPluginHostHTTPBatch(t, exec, mod, pluginHTTPBatchTestRequest{
		Requests: []any{
			httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/ok", TimeoutMS: 2000},
			map[string]any{"method": http.MethodGet, "url": srv.URL + "/typed", "timeout_ms": "2000"},
			map[string]any{"method": http.MethodGet, "url": srv.URL + "/headers", "headers": []string{"x"}},
			httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/ok2", TimeoutMS: 2000},
		},
	})

	require.Positive(t, code)
	require.NotNil(t, resp)
	require.Len(t, resp.Results, 4)

	for _, idx := range []int{0, 3} {
		require.True(t, resp.Results[idx].OK, "item %d: %+v", idx, resp.Results[idx])
		body, err := base64.StdEncoding.DecodeString(resp.Results[idx].Response.BodyBase64)
		require.NoError(t, err)
		assert.Equal(t, "healthy", string(body))
	}
	for _, idx := range []int{1, 2} {
		assert.False(t, resp.Results[idx].OK, "item %d", idx)
		assert.Equal(t, pluginErrInvalid, resp.Results[idx].ErrorCode, "item %d", idx)
		assert.Equal(t, "invalid_request", resp.Results[idx].Error, "item %d", idx)
	}
}

func TestHostHTTPRequestBatchResponseBoundedByGuestBufferOnly(t *testing.T) {
	t.Parallel()

	// 1 MiB per body is within the shared 16 MiB HTTP body limit; three base64
	// bodies together exceed 2 MiB, which must not by itself reject the batch.
	const bodySize = 1024 * 1024
	body := bytes.Repeat([]byte("a"), bodySize)
	srv, exec, mod := newPluginHTTPBatchTestServerExecution(t, func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(body)
	}, 128)

	reqs := []any{
		httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/a", TimeoutMS: 5000},
		httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/b", TimeoutMS: 5000},
		httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/c", TimeoutMS: 5000},
	}

	code, resp := callPluginHostHTTPBatchWithRespLen(t, exec, mod, pluginHTTPBatchTestRequest{Requests: reqs}, 6*1024*1024)
	require.Greater(t, code, int32(2*1024*1024))
	require.NotNil(t, resp)
	require.Len(t, resp.Results, 3)
	for i, item := range resp.Results {
		require.True(t, item.OK, "item %d: error %d", i, item.ErrorCode)
		decoded, err := base64.StdEncoding.DecodeString(item.Response.BodyBase64)
		require.NoError(t, err)
		assert.Len(t, decoded, bodySize)
	}

	smallCode, _ := callPluginHostHTTPBatchWithRespLen(t, exec, mod, pluginHTTPBatchTestRequest{Requests: reqs}, 2*1024*1024)
	assert.Equal(t, pluginErrTooLarge, smallCode)
}

func TestHostHTTPRequestBatchCapsItemTimeoutBelowParentDeadline(t *testing.T) {
	t.Parallel()

	unblock := make(chan struct{})
	t.Cleanup(func() { close(unblock) })

	srv, exec, mod := newPluginHTTPBatchTestServerExecution(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/hang" {
			select {
			case <-unblock:
			case <-r.Context().Done():
			}
			return
		}
		_, _ = w.Write([]byte("fast-ok"))
	}, 16)

	req := pluginHTTPBatchTestRequest{
		Requests: []any{
			httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/fast", TimeoutMS: 30000},
			httpRequestPayload{Method: http.MethodGet, URL: srv.URL + "/hang", TimeoutMS: 30000},
		},
	}
	rawReq, err := json.Marshal(req)
	require.NoError(t, err)

	const (
		reqPtr  = uint32(0)
		respPtr = uint32(64 * 1024)
		respLen = uint32(256 * 1024)
	)
	require.True(t, mod.Memory().Write(reqPtr, rawReq))

	parentCtx, cancel := context.WithTimeout(t.Context(), 1200*time.Millisecond)
	defer cancel()

	n := exec.hostHTTPRequestBatch(parentCtx, mod, reqPtr, uint32(len(rawReq)), respPtr, respLen)
	require.Positive(t, n)
	require.NoError(t, parentCtx.Err(), "batch must finish with headroom before parent deadline")

	rawResp, ok := mod.Memory().Read(respPtr, uint32(n))
	require.True(t, ok)

	var out httpBatchResponsePayload
	require.NoError(t, json.Unmarshal(rawResp, &out))
	require.Len(t, out.Results, 2)
	assert.True(t, out.Results[0].OK)
	assert.False(t, out.Results[1].OK)
	assert.Equal(t, pluginErrTimeout, out.Results[1].ErrorCode)
}
