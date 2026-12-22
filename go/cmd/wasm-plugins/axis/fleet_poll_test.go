package main

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func installNativeHostABI(t *testing.T, hooks *nativeHostABIHooks) {
	t.Helper()
	prev := activeNativeHostABI
	activeNativeHostABI = hooks
	t.Cleanup(func() {
		activeNativeHostABI = prev
	})
}

func paginatedTargetPageHandler(items []map[string]any) func(req, resp []byte) int32 {
	return func(reqBytes, respBuf []byte) int32 {
		var req targetPageRequestPayload
		if len(reqBytes) > 0 {
			if err := json.Unmarshal(reqBytes, &req); err != nil {
				return hostErrCodeInvalid
			}
		}
		limit := clampTargetPageSize(req.Limit)
		offset := 0
		if req.Cursor != "" {
			parsed, err := strconv.Atoi(req.Cursor)
			if err != nil || parsed < 0 || parsed >= len(items) {
				return hostErrCodeInvalid
			}
			offset = parsed
		}
		end := offset + limit
		if end > len(items) {
			end = len(items)
		}
		hasMore := end < len(items)
		nextCursor := ""
		if hasMore {
			nextCursor = strconv.Itoa(end)
		}
		raw, err := json.Marshal(map[string]any{
			"cursor":      strconv.Itoa(offset),
			"limit":       limit,
			"items":       items[offset:end],
			"next_cursor": nextCursor,
			"total":       len(items),
			"has_more":    hasMore,
		})
		if err != nil {
			return hostErrCodeInternal
		}
		if len(raw) > len(respBuf) {
			return hostErrCodeTooLarge
		}
		copy(respBuf, raw)
		return int32(len(raw))
	}
}

func batchHTTPHandlerFromSingle(
	handler func(context.Context, sdk.HTTPRequest) (*sdk.HTTPResponse, error),
	onBatchCall func(int),
) func(req, resp []byte) int32 {
	return func(reqBytes, respBuf []byte) int32 {
		var batchReq batchHTTPRequestPayload
		if err := json.Unmarshal(reqBytes, &batchReq); err != nil {
			return hostErrCodeInvalid
		}
		if onBatchCall != nil {
			onBatchCall(len(batchReq.Requests))
		}
		results := make([]batchHTTPItemWire, len(batchReq.Requests))
		for i, item := range batchReq.Requests {
			resp, err := handler(context.Background(), sdk.HTTPRequest{
				Method:             item.Method,
				URL:                item.URL,
				Headers:            item.Headers,
				Body:               []byte(item.Body),
				ResponseMode:       item.ResponseMode,
				TimeoutMS:          item.TimeoutMS,
				InsecureSkipVerify: item.InsecureSkipVerify,
			})
			if err != nil {
				results[i] = batchHTTPItemWire{
					OK:        false,
					ErrorCode: hostErrCodeInternal,
					Error:     err.Error(),
				}
				continue
			}
			results[i] = batchHTTPItemWire{
				OK: true,
				Response: &batchHTTPResponseWire{
					Status:       resp.Status,
					Headers:      resp.Headers,
					BodyBase64:   base64.StdEncoding.EncodeToString(resp.Body),
					BodyEncoding: "base64",
				},
			}
		}
		raw, err := json.Marshal(batchHTTPResponseEnvelope{Results: results})
		if err != nil {
			return hostErrCodeInternal
		}
		if len(raw) > len(respBuf) {
			return hostErrCodeTooLarge
		}
		copy(respBuf, raw)
		return int32(len(raw))
	}
}

func sha256Hex(v string) string {
	sum := sha256.Sum256([]byte(v))
	return hex.EncodeToString(sum[:])
}

func verifySyntheticDigestAuth(method, uri, header, user, pass, realm, nonce string) bool {
	if !strings.HasPrefix(header, "Digest ") {
		return false
	}
	params := parseSingleDigestParams(strings.TrimPrefix(header, "Digest "))
	if params.realm != realm || params.nonce != nonce {
		return false
	}
	// Extract response and cnonce/nc from header directly.
	var gotResp, gotNC, gotCNonce string
	for _, part := range strings.Split(strings.TrimPrefix(header, "Digest "), ",") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		v = strings.Trim(strings.TrimSpace(v), `"`)
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "response":
			gotResp = v
		case "nc":
			gotNC = v
		case "cnonce":
			gotCNonce = v
		}
	}
	ha1 := sha256Hex(user + ":" + realm + ":" + pass)
	ha2 := sha256Hex(strings.ToUpper(method) + ":" + uri)
	want := sha256Hex(ha1 + ":" + nonce + ":" + gotNC + ":" + gotCNonce + ":auth:" + ha2)
	return gotResp == want
}

func TestAxisFleetBatchPollWithDigestAuthAndStreamingInventory(t *testing.T) {
	const (
		user  = "synth-operator"
		pass  = "synth-digest-pass"
		realm = "AXIS_SYNTH"
		nonce = "0123456789abcdef"
	)

	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.11": {serial: "02005E100011", mac: "02:00:5E:10:00:11", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.12": {serial: "02005E100012", mac: "02:00:5E:10:00:12", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Thermal"},
			"192.0.2.13": {serial: "02005E100013", mac: "02:00:5E:10:00:13", model: "M2999-TEST", fullName: "AXIS M2999-TEST Bullet"},
			"192.0.2.14": {serial: "02005E100014", mac: "02:00:5E:10:00:14", model: "P1999-TEST", fullName: "AXIS P1999-TEST Box"},
			"192.0.2.15": {serial: "02005E100015", mac: "02:00:5E:10:00:15", model: "Q3999-TEST", fullName: "AXIS Q3999-TEST PTZ"},
		},
	}

	digestHandler := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		parsed, err := url.Parse(req.URL)
		if err != nil {
			return nil, err
		}
		auth := req.Headers["Authorization"]
		if !verifySyntheticDigestAuth(req.Method, parsed.RequestURI(), auth, user, pass, realm, nonce) {
			return &sdk.HTTPResponse{
				Status: http.StatusUnauthorized,
				Headers: map[string]string{
					"WWW-Authenticate": fmt.Sprintf(`Digest realm="%s", nonce="%s", algorithm=SHA-256, qop="auth"`, realm, nonce),
				},
			}, nil
		}
		return fleet.handle(ctx, req)
	}

	allItems := []map[string]any{
		{"uid": "sr:cam-11", "ip": "192.0.2.11", "mac": "02:00:5E:10:00:11"},
		{"uid": "sr:cam-12", "ip": "192.0.2.12", "mac": "02:00:5E:10:00:12"},
		{"uid": "sr:cam-13", "ip": "192.0.2.13", "mac": "02:00:5E:10:00:13"},
		{"uid": "sr:cam-14", "ip": "192.0.2.14", "mac": "02:00:5E:10:00:14"},
		{"uid": "sr:cam-15", "ip": "192.0.2.15", "mac": "02:00:5E:10:00:15"},
	}

	var mu sync.Mutex
	var batchCalls int
	var streamedBatches [][]CameraDescriptor

	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler(allItems),
		httpRequestBatch: batchHTTPHandlerFromSingle(digestHandler, func(int) {
			mu.Lock()
			batchCalls++
			mu.Unlock()
		}),
		emitInventoryBatch: func(payload []byte) int32 {
			var batch inventoryBatchPayload
			if err := json.Unmarshal(payload, &batch); err != nil {
				return hostErrCodeInvalid
			}
			if batch.Schema != axisCameraDescriptorSchemaV1 || len(batch.CameraDescriptors) == 0 {
				return hostErrCodeInvalid
			}
			mu.Lock()
			streamedBatches = append(streamedBatches, batch.CameraDescriptors)
			mu.Unlock()
			return hostErrCodeOK
		},
	})

	// Compact paginated config carries no inline items; targets come exclusively
	// from get_target_page in pages of 2 (3 pages total for 5 cameras).
	rawCfg, err := json.Marshal(map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"scheme":                 "https",
			"timeout_ms":             10000,
			"username":               user,
			"password":               pass,
			"insecure_skip_verify":   true,
			"discover_streams":       true,
			"batch_size":             2,
			"http_batch_concurrency": 4,
		},
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"entity":     "devices",
				"delivery":   "paginated",
				"item_count": 5,
				"items":      []any{},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON: rawCfg,
		HTTPHandler: func(context.Context, sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			t.Fatal("sequential http_request must not be called when http_request_batch is available")
			return nil, nil
		},
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var result struct {
		Status  string            `json:"status"`
		Summary string            `json:"summary"`
		Details string            `json:"details"`
		Labels  map[string]string `json:"labels"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	if result.Status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", result.Status, result.Summary)
	}
	if result.Summary != "AXIS fleet: 5/5 cameras ok, 5 streams" {
		t.Fatalf("summary = %q", result.Summary)
	}
	if result.Labels["camera_count"] != "5" {
		t.Fatalf("camera_count label = %q, want 5", result.Labels["camera_count"])
	}
	if batchCalls == 0 {
		t.Fatal("expected http_request_batch to be used")
	}

	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	if len(details.CameraDescriptors) != 0 {
		t.Fatalf("expected compact submit_result with 0 embedded descriptors when streamed, got %d", len(details.CameraDescriptors))
	}
	if len(details.Streams) != 0 {
		t.Fatalf("expected compact submit_result with 0 embedded streams when streamed, got %d", len(details.Streams))
	}
	if details.InventoryComplete {
		t.Fatal("streamed fleet summary must not set inventory_complete with empty embedded descriptors")
	}
	if details.Metadata["inventory_streamed"] != true {
		t.Fatalf("metadata.inventory_streamed = %v, want true", details.Metadata["inventory_streamed"])
	}
	if details.Metadata["pages_processed"] != float64(3) {
		t.Fatalf("metadata.pages_processed = %v, want 3", details.Metadata["pages_processed"])
	}
	if len(streamedBatches) != 3 {
		t.Fatalf("expected 3 streamed inventory batches (pages of 2, 2, 1), got %d", len(streamedBatches))
	}

	seen := map[string]bool{}
	for _, batch := range streamedBatches {
		for _, desc := range batch {
			if seen[desc.CameraID] {
				t.Fatalf("duplicate camera descriptor emitted: %s", desc.CameraID)
			}
			seen[desc.CameraID] = true
			if desc.SourceURL != "" {
				t.Fatalf("streamed descriptor %s leaked source_url %q", desc.CameraID, desc.SourceURL)
			}
			if !strings.HasPrefix(desc.SourceOrigin, "rtsp://192.0.2.") {
				t.Fatalf("streamed descriptor %s source_origin = %q, want rtsp://192.0.2.*", desc.CameraID, desc.SourceOrigin)
			}
			if desc.AvailabilityStatus != "available" {
				t.Fatalf("streamed descriptor %s availability = %q, want available", desc.CameraID, desc.AvailabilityStatus)
			}
			for _, p := range desc.StreamProfiles {
				if p.SourceURLOverride != "" {
					t.Fatalf("streamed profile leaked source_url_override %q", p.SourceURLOverride)
				}
				if p.SourceOrigin == "" {
					t.Fatalf("streamed profile missing source_origin")
				}
			}
		}
	}
	if len(seen) != 5 {
		t.Fatalf("expected 5 unique streamed cameras, got %d (%v)", len(seen), seen)
	}
	if strings.Contains(string(capture.ResultJSON), pass) {
		t.Fatal("result JSON leaked VAPIX password")
	}
}

func TestAxisFleetPaginatedTargetsFailClosedWithoutHostCapability(t *testing.T) {
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: func(_, _ []byte) int32 { return hostErrCodeDenied },
	})

	rawCfg, _ := json.Marshal(map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"scheme": "https",
		},
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"entity":     "devices",
				"delivery":   "paginated",
				"item_count": 250,
				"items":      []any{},
			},
		},
	})

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: rawCfg}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var result struct {
		Status  string `json:"status"`
		Summary string `json:"summary"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	if result.Status != string(sdk.StatusUnknown) {
		t.Fatalf("status = %q, want UNKNOWN when paginated targets cannot be read (summary=%q)", result.Status, result.Summary)
	}
	if !strings.Contains(result.Summary, "get_target_page") {
		t.Fatalf("summary = %q, want mention of get_target_page", result.Summary)
	}
}

func TestAxisFleetGracefulFallbackWhenBatchCapabilitiesAbsent(t *testing.T) {
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage:      func(_, _ []byte) int32 { return hostErrCodeDenied },
		httpRequestBatch:   func(_, _ []byte) int32 { return hostErrCodeDenied },
		emitInventoryBatch: func(_ []byte) int32 { return hostErrCodeDenied },
	})

	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.21": {serial: "02005E100021", mac: "02:00:5E:10:00:21", model: "P3999-TEST", fullName: "AXIS P3999-TEST Dome"},
			"192.0.2.22": {serial: "02005E100022", mac: "02:00:5E:10:00:22", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Thermal"},
		},
	}

	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-21", "ip": "192.0.2.21"},
		{"uid": "sr:cam-22", "ip": "192.0.2.22"},
	}, false))

	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}
	if !details.InventoryComplete {
		t.Fatal("fallback inline check must report inventory_complete=true")
	}
	if len(details.CameraDescriptors) != 2 {
		t.Fatalf("fallback camera_descriptors = %d, want 2", len(details.CameraDescriptors))
	}
	if details.Metadata["batch_http_used"] != false {
		t.Fatalf("batch_http_used = %v, want false", details.Metadata["batch_http_used"])
	}
}

func TestAxisSourceResolutionFindsCameraAcrossTargetPages(t *testing.T) {
	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.31": {serial: "02005E100031", mac: "02:00:5E:10:00:31", model: "P3999-TEST"},
			"192.0.2.32": {serial: "02005E100032", mac: "02:00:5E:10:00:32", model: "Q1999-TEST"},
			"192.0.2.33": {serial: "02005E100033", mac: "02:00:5E:10:00:33", model: "M2999-TEST"},
		},
	}
	items := []map[string]any{
		{"uid": "sr:cam-31", "ip": "192.0.2.31", "mac": "02:00:5E:10:00:31"},
		{"uid": "sr:cam-32", "ip": "192.0.2.32", "mac": "02:00:5E:10:00:32"},
		{"uid": "sr:cam-33", "ip": "192.0.2.33", "mac": "02:00:5E:10:00:33"},
	}

	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler(items),
	})

	rawCfg, _ := json.Marshal(map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"scheme":     "https",
			"username":   "invented-user",
			"password":   "invented-pass",
			"batch_size": 2,
		},
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"entity":     "devices",
				"delivery":   "paginated",
				"item_count": 3,
				"items":      []any{},
			},
		},
		sdk.CameraSourceResolutionRequestConfigKey: map[string]any{
			"schema":            sdk.CameraSourceResolutionRequestSchemaV1,
			"vendor_camera_id":  "02005E100033",
			"vendor_profile_id": "default",
		},
	})

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  rawCfg,
		HTTPHandler: fleet.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	var resolution sdk.CameraSourceResolution
	if err := json.Unmarshal(capture.ResultJSON, &resolution); err != nil {
		t.Fatalf("decode resolution: %v", err)
	}
	wantURL := "rtsp://invented-user:invented-pass@192.0.2.33/axis-media/media.amp?videocodec=h264"
	if resolution.URL != wantURL {
		t.Fatalf("url = %q, want %q (failure=%q %q)", resolution.URL, wantURL, resolution.FailureClass, resolution.FailureDetail)
	}
	if len(fleet.requests["192.0.2.31"]) != 0 || len(fleet.requests["192.0.2.32"]) != 0 {
		t.Fatalf("paginated MAC lookup should not have probed earlier pages: %v", fleet.requests)
	}
}

func syntheticFleetDescriptors(count int, metadataBytes int) []CameraDescriptor {
	padding := strings.Repeat("x", metadataBytes)
	descriptors := make([]CameraDescriptor, count)
	for i := range descriptors {
		descriptors[i] = CameraDescriptor{
			DeviceUID:    fmt.Sprintf("sr:cam-%04d", i),
			Vendor:       "axis",
			CameraID:     fmt.Sprintf("CAM%04d", i),
			SourceOrigin: "rtsp://192.0.2.10",
			Metadata:     map[string]interface{}{"note": padding},
		}
	}
	return descriptors
}

func TestAxisFleetInventoryEmbedsOnlyUnadmittedDescriptorsAfterPartialAdmission(t *testing.T) {
	var admitted []string
	calls := 0
	installNativeHostABI(t, &nativeHostABIHooks{
		emitInventoryBatch: func(payload []byte) int32 {
			calls++
			if calls > 1 {
				return hostErrCodeInternal
			}
			var batch inventoryBatchPayload
			if err := json.Unmarshal(payload, &batch); err != nil {
				return hostErrCodeInvalid
			}
			for _, d := range batch.CameraDescriptors {
				admitted = append(admitted, d.DeviceUID)
			}
			return hostErrCodeOK
		},
	})

	descriptors := syntheticFleetDescriptors(500, 0)
	details := ResultDetails{Metadata: map[string]interface{}{}}
	var inventory fleetInventory
	warning := inventory.add(&details, descriptors, nil)

	if warning == "" {
		t.Fatal("a host admission failure must be reported, not treated as an unsupported capability")
	}
	if len(admitted)+len(details.CameraDescriptors) != len(descriptors) {
		t.Fatalf("admitted %d + embedded %d != %d descriptors", len(admitted), len(details.CameraDescriptors), len(descriptors))
	}
	seen := make(map[string]bool, len(admitted))
	for _, uid := range admitted {
		seen[uid] = true
	}
	for _, d := range details.CameraDescriptors {
		if seen[d.DeviceUID] {
			t.Fatalf("descriptor %s was both admitted and embedded", d.DeviceUID)
		}
	}
	if inventory.streamed(&details) {
		t.Fatal("a partially admitted inventory must not report inventory_streamed")
	}
}

func TestAxisFleetInventoryUngrantedCapabilityEmbedsWithoutWarning(t *testing.T) {
	installNativeHostABI(t, &nativeHostABIHooks{
		emitInventoryBatch: func([]byte) int32 { return hostErrCodeDenied },
	})
	descriptors := syntheticFleetDescriptors(3, 0)
	details := ResultDetails{Metadata: map[string]interface{}{}}
	var inventory fleetInventory

	if warning := inventory.add(&details, descriptors, nil); warning != "" {
		t.Fatalf("warning = %q, want none for an ungranted capability", warning)
	}
	if len(details.CameraDescriptors) != 3 {
		t.Fatalf("embedded %d descriptors, want 3", len(details.CameraDescriptors))
	}
}

func TestAxisFleetEmbeddedInventoryStaysUnderResultLimit(t *testing.T) {
	installNativeHostABI(t, &nativeHostABIHooks{
		emitInventoryBatch: func([]byte) int32 { return hostErrCodeDenied },
	})
	details := ResultDetails{Metadata: map[string]interface{}{}}
	var inventory fleetInventory
	for page := 0; page < 20; page++ {
		inventory.add(&details, syntheticFleetDescriptors(100, 1024), nil)
	}
	details.InventoryComplete = true
	inventory.annotate(&details)

	raw, err := json.Marshal(details)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	if len(raw) >= axisHostMaxBufferBytes {
		t.Fatalf("embedded fallback result is %d bytes, host limit is %d", len(raw), axisHostMaxBufferBytes)
	}
	if details.InventoryComplete || details.Metadata["inventory_truncated"] != true {
		t.Fatalf("truncated inventory must be marked incomplete: complete=%v truncated=%v",
			details.InventoryComplete, details.Metadata["inventory_truncated"])
	}
}

func TestAxisFleetPullWebSocketStopsAtFleetBudget(t *testing.T) {
	origDial := axisEventWebSocketConnect
	t.Cleanup(func() { axisEventWebSocketConnect = origDial })
	dials := 0
	axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
		dials++
		return &stubAxisEventWebSocket{}, nil
	}

	cam := &mockMQTTCamera{serial: "02005E100070", mac: "02:00:5E:10:00:70", model: "P3999-TEST"}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(cam.handle, nil),
	})

	cfg := defaultConfig()
	cfg.Scheme = "https"
	cfg.CollectEvents = true
	executor := newBatchHTTPExecutor(cfg)
	executor.budget = axisFleetBudget{deadline: time.Now()}

	targets := []axisTarget{{Host: "192.0.2.70"}, {Host: "192.0.2.71"}}
	cameras, err := executor.pollPage(context.Background(), targets, axisEventModePullWebSocket, len(targets))
	if err != nil {
		t.Fatalf("pollPage: %v", err)
	}
	if dials != 0 {
		t.Fatalf("opened %d event websockets after the fleet budget was spent", dials)
	}
	for _, c := range cameras {
		if !c.eventsSkipped {
			t.Fatalf("camera %s did not record skipped event collection", c.target.Host)
		}
	}
}

func TestAxisFleetRuleBindingsDigestAuthIsolation(t *testing.T) {
	type cameraExpectation struct {
		user               string
		pass               string
		realm              string
		nonce              string
		scheme             string
		httpPort           string
		insecureSkipVerify bool
		timeoutMS          int
		wantOrigin         string
	}
	expectations := map[string]cameraExpectation{
		"192.0.2.10": {
			user:               "synth-op-alpha",
			pass:               "synth-secret-alpha-1",
			realm:              "AXIS_ALPHA",
			nonce:              "aaaa1111bbbb2222",
			scheme:             "https",
			httpPort:           "8443",
			insecureSkipVerify: false,
			timeoutMS:          11000,
			wantOrigin:         "rtsp://192.0.2.10:8554",
		},
		"192.0.2.11": {
			user:               "synth-op-beta",
			pass:               "synth-secret-beta-2",
			realm:              "AXIS_BETA",
			nonce:              "cccc3333dddd4444",
			scheme:             "http",
			httpPort:           "8080",
			insecureSkipVerify: true,
			timeoutMS:          22000,
			wantOrigin:         "rtsp://192.0.2.11",
		},
		"198.51.100.12": {
			user:               "synth-op-gamma",
			pass:               "synth-secret-gamma-3",
			realm:              "AXIS_GAMMA",
			nonce:              "eeee5555ffff6666",
			scheme:             "https",
			httpPort:           "",
			insecureSkipVerify: false,
			timeoutMS:          15000,
			wantOrigin:         "rtsp://198.51.100.12:9554",
		},
	}

	fleet := &fleetMockHandler{
		cameras: map[string]fleetMockCamera{
			"192.0.2.10":    {serial: "02005E200010", mac: "02:00:5E:20:00:10", model: "P3999-TEST", fullName: "AXIS P3999-TEST Alpha"},
			"192.0.2.11":    {serial: "02005E200011", mac: "02:00:5E:20:00:11", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Beta"},
			"198.51.100.12": {serial: "02005E200012", mac: "02:00:5E:20:00:12", model: "M2999-TEST", fullName: "AXIS M2999-TEST Gamma"},
		},
	}

	var mu sync.Mutex
	var batchCalls int
	var streamed []CameraDescriptor
	transportErrors := map[string]string{}
	exactTimeoutHits := map[string]int{}

	perCameraDigestHandler := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		parsed, err := url.Parse(req.URL)
		if err != nil {
			return nil, err
		}
		host := parsed.Hostname()
		exp, ok := expectations[host]
		if !ok {
			return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
		}
		isPTZProbe := strings.Contains(parsed.RawQuery, "Properties.PTZ")
		timeoutOK := req.TimeoutMS == exp.timeoutMS
		if isPTZProbe {
			// PTZ probes are bounded by the fleet PTZ reserve, never exceeding the camera timeout.
			timeoutOK = req.TimeoutMS > 0 && req.TimeoutMS <= exp.timeoutMS
		} else if timeoutOK {
			mu.Lock()
			exactTimeoutHits[host]++
			mu.Unlock()
		}
		if parsed.Scheme != exp.scheme || parsed.Port() != exp.httpPort ||
			req.InsecureSkipVerify != exp.insecureSkipVerify || !timeoutOK {
			mu.Lock()
			transportErrors[host] = fmt.Sprintf(
				"got scheme=%s port=%s skip=%v timeout=%d; want scheme=%s port=%s skip=%v timeout=%d",
				parsed.Scheme, parsed.Port(), req.InsecureSkipVerify, req.TimeoutMS,
				exp.scheme, exp.httpPort, exp.insecureSkipVerify, exp.timeoutMS,
			)
			mu.Unlock()
		}
		auth := req.Headers["Authorization"]
		if !verifySyntheticDigestAuth(req.Method, parsed.RequestURI(), auth, exp.user, exp.pass, exp.realm, exp.nonce) {
			return &sdk.HTTPResponse{
				Status: http.StatusUnauthorized,
				Headers: map[string]string{
					"WWW-Authenticate": fmt.Sprintf(`Digest realm="%s", nonce="%s", algorithm=SHA-256, qop="auth"`, exp.realm, exp.nonce),
				},
			}, nil
		}
		return fleet.handle(ctx, req)
	}

	pagedItems := []map[string]any{
		{"uid": "sr:cam-a", "ip": "192.0.2.10", "mac": "02:00:5E:20:00:10", "credential_rule_id": "rule-alpha"},
		{"uid": "sr:cam-b", "ip": "192.0.2.11", "mac": "02:00:5E:20:00:11", "credential_rule_id": "rule-beta"},
		{"uid": "sr:cam-c", "ip": "198.51.100.12", "mac": "02:00:5E:20:00:12", "credential_rule_id": "rule-gamma"},
	}

	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler(pagedItems),
		httpRequestBatch: batchHTTPHandlerFromSingle(perCameraDigestHandler, func(int) {
			mu.Lock()
			batchCalls++
			mu.Unlock()
		}),
		emitInventoryBatch: func(payload []byte) int32 {
			var batch inventoryBatchPayload
			if err := json.Unmarshal(payload, &batch); err != nil {
				return hostErrCodeInvalid
			}
			mu.Lock()
			streamed = append(streamed, batch.CameraDescriptors...)
			mu.Unlock()
			return hostErrCodeOK
		},
	})

	rawCfg, err := json.Marshal(map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"rule_bindings": map[string]any{
				"rule-alpha": map[string]any{
					"credential_rule_id":     "rule-alpha",
					"username":               expectations["192.0.2.10"].user,
					"password":               expectations["192.0.2.10"].pass,
					"scheme":                 "https",
					"http_port":              8443,
					"rtsp_port":              8554,
					"timeout_ms":             11000,
					"insecure_skip_verify":   false,
					"discover_streams":       true,
					"batch_size":             3,
					"http_batch_concurrency": 4,
				},
				"rule-beta": map[string]any{
					"credential_rule_id":     "rule-beta",
					"username":               expectations["192.0.2.11"].user,
					"password":               expectations["192.0.2.11"].pass,
					"scheme":                 "http",
					"http_port":              8080,
					"rtsp_port":              554,
					"timeout_ms":             22000,
					"insecure_skip_verify":   true,
					"discover_streams":       true,
					"batch_size":             3,
					"http_batch_concurrency": 4,
				},
				"rule-gamma": map[string]any{
					"credential_rule_id":     "rule-gamma",
					"username":               expectations["198.51.100.12"].user,
					"password":               expectations["198.51.100.12"].pass,
					"scheme":                 "https",
					"rtsp_port":              9554,
					"timeout_ms":             15000,
					"insecure_skip_verify":   false,
					"discover_streams":       true,
					"batch_size":             3,
					"http_batch_concurrency": 4,
				},
			},
		},
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"entity":     "devices",
				"delivery":   "paginated",
				"item_count": 3,
				"items":      []any{},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON: rawCfg,
		HTTPHandler: func(context.Context, sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			t.Fatal("sequential http_request must not be called when http_request_batch is available")
			return nil, nil
		},
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	if len(transportErrors) > 0 {
		t.Fatalf("per-target transport mismatches: %v", transportErrors)
	}
	for host := range expectations {
		if exactTimeoutHits[host] == 0 {
			t.Fatalf("camera %s did not receive any non-PTZ request with its configured timeout", host)
		}
	}

	var result struct {
		Status  string `json:"status"`
		Summary string `json:"summary"`
		Details string `json:"details"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	if result.Status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", result.Status, result.Summary)
	}
	if result.Summary != "AXIS fleet: 3/3 cameras ok, 3 streams" {
		t.Fatalf("summary = %q", result.Summary)
	}
	if batchCalls == 0 {
		t.Fatal("expected http_request_batch to execute")
	}
	if len(streamed) != 3 {
		t.Fatalf("streamed descriptors = %d, want 3", len(streamed))
	}

	originsByHost := map[string]string{}
	for _, desc := range streamed {
		host, _ := desc.Metadata["camera_host"].(string)
		originsByHost[host] = desc.SourceOrigin
	}
	for host, exp := range expectations {
		if originsByHost[host] != exp.wantOrigin {
			t.Fatalf("camera %s source_origin = %q, want %q", host, originsByHost[host], exp.wantOrigin)
		}
		if strings.Contains(string(capture.ResultJSON), exp.pass) {
			t.Fatalf("result JSON leaked password for %s", host)
		}
		for _, entry := range capture.Logs {
			if strings.Contains(entry.Message, exp.pass) {
				t.Fatalf("log leaked password for %s: %q", host, entry.Message)
			}
		}
	}
}

func TestAxisFleetRuleBindingsMissingRuleFailsOnlyAffectedTarget(t *testing.T) {
	for _, mode := range []string{"batch", "legacy"} {
		t.Run(mode, func(t *testing.T) {
			fleet := &fleetMockHandler{
				cameras: map[string]fleetMockCamera{
					"192.0.2.10":    {serial: "02005E210010", mac: "02:00:5E:21:00:10", model: "P3999-TEST", fullName: "AXIS P3999-TEST One"},
					"192.0.2.11":    {serial: "02005E210011", mac: "02:00:5E:21:00:11", model: "Q1999-TEST", fullName: "AXIS Q1999-TEST Missing"},
					"198.51.100.12": {serial: "02005E210012", mac: "02:00:5E:21:00:12", model: "M2999-TEST", fullName: "AXIS M2999-TEST Two"},
				},
			}

			var streamed []CameraDescriptor
			if mode == "batch" {
				installNativeHostABI(t, &nativeHostABIHooks{
					httpRequestBatch: batchHTTPHandlerFromSingle(fleet.handle, nil),
					emitInventoryBatch: func(payload []byte) int32 {
						var batch inventoryBatchPayload
						if err := json.Unmarshal(payload, &batch); err != nil {
							return hostErrCodeInvalid
						}
						streamed = append(streamed, batch.CameraDescriptors...)
						return hostErrCodeOK
					},
				})
			} else {
				installNativeHostABI(t, &nativeHostABIHooks{
					getTargetPage:      func(_, _ []byte) int32 { return hostErrCodeDenied },
					httpRequestBatch:   func(_, _ []byte) int32 { return hostErrCodeDenied },
					emitInventoryBatch: func(_ []byte) int32 { return hostErrCodeDenied },
				})
			}

			rawCfg, err := json.Marshal(map[string]any{
				"schema": sdk.PluginInputsSchemaV1,
				"template": map[string]any{
					"rule_bindings": map[string]any{
						"rule-one": map[string]any{
							"username":         "user-one",
							"password":         "synth-secret-one",
							"scheme":           "https",
							"discover_streams": true,
						},
						"rule-two": map[string]any{
							"username":         "user-two",
							"password":         "synth-secret-two",
							"scheme":           "https",
							"discover_streams": true,
						},
					},
				},
				"inputs": []map[string]any{
					{
						"entity": "devices",
						"items": []map[string]any{
							{"uid": "sr:cam-1", "ip": "192.0.2.10", "mac": "02:00:5E:21:00:10", "credential_rule_id": "rule-one"},
							{"uid": "sr:cam-missing", "ip": "192.0.2.11", "mac": "02:00:5E:21:00:11", "credential_rule_id": "rule-unknown"},
							{"uid": "sr:cam-2", "ip": "198.51.100.12", "mac": "02:00:5E:21:00:12", "credential_rule_id": "rule-two"},
						},
					},
				},
			})
			if err != nil {
				t.Fatalf("marshal config: %v", err)
			}

			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON:  rawCfg,
				HTTPHandler: fleet.handle,
			}, func() error {
				run_check()
				return nil
			})
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}

			var result struct {
				Status  string `json:"status"`
				Summary string `json:"summary"`
				Details string `json:"details"`
			}
			if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
				t.Fatalf("decode result: %v", err)
			}
			if result.Status != string(sdk.StatusWarning) {
				t.Fatalf("status = %q, want WARNING (summary=%q)", result.Status, result.Summary)
			}
			if result.Summary != "AXIS fleet: 2/3 cameras ok, 2 streams" {
				t.Fatalf("summary = %q", result.Summary)
			}
			if len(fleet.requests["192.0.2.11"]) != 0 {
				t.Fatalf("target with missing rule binding must not be contacted, got %v", fleet.requests["192.0.2.11"])
			}

			var details ResultDetails
			if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
				t.Fatalf("decode details: %v", err)
			}
			gotDescriptors := streamed
			if mode == "legacy" {
				gotDescriptors = details.CameraDescriptors
			}
			if len(gotDescriptors) != 2 {
				t.Fatalf("descriptors = %d, want 2 healthy cameras", len(gotDescriptors))
			}
			rawWarnings, _ := json.Marshal(details.Metadata["warnings"])
			if !strings.Contains(string(rawWarnings), "rule-unknown") {
				t.Fatalf("warnings = %s, want mention of missing rule-unknown", rawWarnings)
			}
			for _, secret := range []string{"synth-secret-one", "synth-secret-two"} {
				if strings.Contains(string(capture.ResultJSON), secret) {
					t.Fatalf("result leaked secret %q", secret)
				}
			}
		})
	}
}

func TestAxisFleetSummaryReportsEffectiveRuleBindingSettings(t *testing.T) {
	bindings := func(secondScheme string) map[string]any {
		return map[string]any{
			"rule-one": map[string]any{
				"username": "user-one", "password": "synth-secret-one",
				"scheme": "http", "event_mode": "disabled", "discover_streams": false,
			},
			"rule-two": map[string]any{
				"username": "user-two", "password": "synth-secret-two",
				"scheme": secondScheme, "event_mode": "disabled", "discover_streams": false,
			},
		}
	}

	cases := []struct {
		name         string
		secondScheme string
		wantScheme   string
	}{
		{name: "uniform", secondScheme: "http", wantScheme: "http"},
		{name: "mixed", secondScheme: "https", wantScheme: axisFleetSettingMixed},
	}

	for _, tc := range cases {
		for _, mode := range []string{"batch", "legacy"} {
			t.Run(tc.name+"/"+mode, func(t *testing.T) {
				fleet := &fleetMockHandler{
					cameras: map[string]fleetMockCamera{
						"192.0.2.10":    {serial: "02005E220010", mac: "02:00:5E:22:00:10", model: "P3999-TEST", fullName: "AXIS P3999-TEST One"},
						"198.51.100.12": {serial: "02005E220012", mac: "02:00:5E:22:00:12", model: "M2999-TEST", fullName: "AXIS M2999-TEST Two"},
					},
				}
				if mode == "batch" {
					installNativeHostABI(t, &nativeHostABIHooks{
						httpRequestBatch:   batchHTTPHandlerFromSingle(fleet.handle, nil),
						emitInventoryBatch: func(_ []byte) int32 { return hostErrCodeOK },
					})
				} else {
					installNativeHostABI(t, &nativeHostABIHooks{
						getTargetPage:      func(_, _ []byte) int32 { return hostErrCodeDenied },
						httpRequestBatch:   func(_, _ []byte) int32 { return hostErrCodeDenied },
						emitInventoryBatch: func(_ []byte) int32 { return hostErrCodeDenied },
					})
				}

				rawCfg, err := json.Marshal(map[string]any{
					"schema":   sdk.PluginInputsSchemaV1,
					"template": map[string]any{"rule_bindings": bindings(tc.secondScheme)},
					"inputs": []map[string]any{{
						"entity": "devices",
						"items": []map[string]any{
							{"uid": "sr:cam-1", "ip": "192.0.2.10", "mac": "02:00:5E:22:00:10", "credential_rule_id": "rule-one"},
							{"uid": "sr:cam-2", "ip": "198.51.100.12", "mac": "02:00:5E:22:00:12", "credential_rule_id": "rule-two"},
						},
					}},
				})
				if err != nil {
					t.Fatalf("marshal config: %v", err)
				}

				capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
					ConfigJSON:  rawCfg,
					HTTPHandler: fleet.handle,
				}, func() error {
					run_check()
					return nil
				})
				if err != nil {
					t.Fatalf("RunLocalHost: %v", err)
				}

				var result struct {
					Details string            `json:"details"`
					Labels  map[string]string `json:"labels"`
				}
				if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
					t.Fatalf("decode result: %v", err)
				}
				if result.Labels["camera_scheme"] != tc.wantScheme {
					t.Fatalf("camera_scheme label = %q, want %q", result.Labels["camera_scheme"], tc.wantScheme)
				}

				var details ResultDetails
				if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
					t.Fatalf("decode details: %v", err)
				}
				if details.Metadata["event_mode"] != axisEventModeDisabled {
					t.Fatalf("event_mode metadata = %v, want %q", details.Metadata["event_mode"], axisEventModeDisabled)
				}
				if details.Metadata["discover_streams"] != false {
					t.Fatalf("discover_streams metadata = %v, want false", details.Metadata["discover_streams"])
				}
				if mode == "batch" && result.Labels["event_mode"] != axisEventModeDisabled {
					t.Fatalf("event_mode label = %q, want %q", result.Labels["event_mode"], axisEventModeDisabled)
				}
			})
		}
	}
}
