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

func callPluginHostHTTPBatch(
	t *testing.T,
	exec *pluginExecution,
	mod api.Module,
	req httpBatchRequestPayload,
) (int32, *httpBatchResponsePayload) {
	t.Helper()

	rawReq, err := json.Marshal(req)
	require.NoError(t, err)

	const (
		reqPtr  = uint32(0)
		respPtr = uint32(64 * 1024)
		respLen = uint32(256 * 1024)
	)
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

func TestHostHTTPRequestBatchRequiresCapability(t *testing.T) {
	t.Parallel()

	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	// Default helper grants only http_request, not http_request_batch.
	code, _ := callPluginHostHTTPBatch(t, exec, mod, httpBatchRequestPayload{
		Requests: []httpRequestPayload{{Method: http.MethodGet, URL: "http://127.0.0.1:80/ping"}},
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

	reqs := make([]httpRequestPayload, 12)
	for i := range reqs {
		reqs[i] = httpRequestPayload{
			Method:    http.MethodGet,
			URL:       fmt.Sprintf("%s/cam/%d", srv.URL, i),
			TimeoutMS: 2000,
		}
	}

	start := time.Now()
	code, resp := callPluginHostHTTPBatch(t, exec, mod, httpBatchRequestPayload{
		Requests:       reqs,
		MaxConcurrency: 4,
	})
	elapsed := time.Since(start)

	require.Greater(t, code, int32(0))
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

	// 12 requests x 40ms with max_concurrency=4 should run in ~120ms (<450ms),
	// well below 480ms sequential, and peak in-flight must never exceed 4.
	assert.LessOrEqual(t, maxInFlight.Load(), int32(4))
	assert.GreaterOrEqual(t, maxInFlight.Load(), int32(2))
	assert.Less(t, elapsed, 450*time.Millisecond)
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

	code, resp := callPluginHostHTTPBatch(t, exec, mod, httpBatchRequestPayload{
		Requests: []httpRequestPayload{
			{Method: http.MethodGet, URL: srv.URL + "/ok", TimeoutMS: 2000},
			{Method: http.MethodGet, URL: "http://198.51.100.20/forbidden", TimeoutMS: 2000},
			{Method: http.MethodGet, URL: srv.URL + "/slow", TimeoutMS: 50},
			{Method: http.MethodGet, URL: "://bad-url", TimeoutMS: 2000},
		},
		MaxConcurrency: 4,
	})

	require.Greater(t, code, int32(0))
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

func TestHostHTTPRequestBatchRejectsEmptyOrOversizedBatch(t *testing.T) {
	t.Parallel()

	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	exec.assignment.Capabilities[pluginCapabilityHTTPRequestBatch] = true

	emptyCode, _ := callPluginHostHTTPBatch(t, exec, mod, httpBatchRequestPayload{Requests: []httpRequestPayload{}})
	assert.Equal(t, pluginErrInvalid, emptyCode)

	oversized := make([]httpRequestPayload, pluginHTTPBatchMaxItems+1)
	for i := range oversized {
		oversized[i] = httpRequestPayload{Method: http.MethodGet, URL: "http://127.0.0.1/ok"}
	}
	overCode, _ := callPluginHostHTTPBatch(t, exec, mod, httpBatchRequestPayload{Requests: oversized})
	assert.Equal(t, pluginErrInvalid, overCode)
}
