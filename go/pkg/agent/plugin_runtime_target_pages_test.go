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
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/tetratelabs/wazero/api"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

func callPluginHostTargetPageWithRespLen(
	t *testing.T,
	exec *pluginExecution,
	mod api.Module,
	rawReq []byte,
	respLen uint32,
) (int32, *pluginTargetPageResponse) {
	t.Helper()

	const (
		reqPtr  = uint32(0)
		respPtr = uint32(16 * 1024)
	)
	require.Less(t, len(rawReq), int(respPtr), "target page request overlaps response buffer")
	if len(rawReq) > 0 {
		require.True(t, mod.Memory().Write(reqPtr, rawReq), "write target page request")
	}

	n := exec.hostGetTargetPage(t.Context(), mod, reqPtr, uint32(len(rawReq)), respPtr, respLen)
	if n <= 0 {
		return n, nil
	}

	rawResp, ok := mod.Memory().Read(respPtr, uint32(n))
	require.True(t, ok, "read target page response")

	var out pluginTargetPageResponse
	require.NoError(t, json.Unmarshal(rawResp, &out))
	return n, &out
}

func syntheticCameraTargetItems(count int) []map[string]any {
	items := make([]map[string]any, 0, count)
	for i := range count {
		octet3 := (i / 250) % 256
		octet4 := (i % 250) + 1
		// RFC 5737 synthetic address space (192.0.2.0/24 / 198.51.100.0/24 / 203.0.113.0/24).
		var ip string
		switch octet3 % 3 {
		case 0:
			ip = fmt.Sprintf("192.0.2.%d", octet4)
		case 1:
			ip = fmt.Sprintf("198.51.100.%d", octet4)
		default:
			ip = fmt.Sprintf("203.0.113.%d", octet4)
		}
		items = append(items, map[string]any{
			"uid":      fmt.Sprintf("sr:device:cam-%04d", i+1),
			"ip":       ip,
			"hostname": fmt.Sprintf("cam-%04d.example.invalid", i+1),
			"vendor":   "AXIS",
			"site":     fmt.Sprintf("site-%02d", (i%4)+1),
			"zone":     fmt.Sprintf("zone-%02d", (i%8)+1),
		})
	}
	return items
}

func TestHostGetTargetPageRequiresCapability(t *testing.T) {
	t.Parallel()

	exec, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	rawReq, err := json.Marshal(pluginTargetPageRequest{Cursor: "", Limit: 10})
	require.NoError(t, err)

	code, resp := callPluginHostTargetPageWithRespLen(t, exec, mod, rawReq, 64*1024)
	assert.Equal(t, pluginErrDenied, code)
	assert.Nil(t, resp)
}

func TestHostGetTargetPageStreams2400SyntheticTargetsAcrossPages(t *testing.T) {
	t.Parallel()

	const totalTargets = 2400
	items := syntheticCameraTargetItems(totalTargets)

	hostEnvelope := map[string]any{
		"schema": pluginTargetPagesSchema,
		"inputs": []map[string]any{
			{
				"name":        "targets",
				"entity":      "devices",
				"query":       "in:devices vendor:AXIS",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  strings.Repeat("a", 64),
				"delivery":    pluginTargetDeliveryPaginated,
				"item_count":  totalTargets,
				"items":       items,
			},
		},
	}
	hostParamsJSON, err := json.Marshal(hostEnvelope)
	require.NoError(t, err)

	compactParams := map[string]any{
		"schema":         pluginInputsSchemaV1,
		"policy_id":      "policy-fleet-cam",
		"policy_version": 1,
		"agent_id":       "agent-site-01",
		"generated_at":   "2026-12-21T16:00:00Z",
		"template":       map[string]any{"event_mode": "mqtt_push"},
		"inputs": []map[string]any{
			{
				"name":        "targets",
				"entity":      "devices",
				"query":       "in:devices vendor:AXIS",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  strings.Repeat("a", 64),
				"delivery":    pluginTargetDeliveryPaginated,
				"item_count":  totalTargets,
				"items":       []any{},
			},
		},
	}
	paramsJSON, err := json.Marshal(compactParams)
	require.NoError(t, err)

	assignment := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId:   "assign-fleet-2400",
		PluginId:       "axis-camera",
		PackageId:      "pkg-axis-1",
		Version:        "2.0.0",
		Entrypoint:     "run_check",
		Capabilities:   []string{"get_config", "submit_result", pluginCapabilityGetTargetPage},
		ParamsJson:     paramsJSON,
		HostParamsJson: hostParamsJSON,
	}, logger.NewTestLogger())

	// get_config stays compact even with 2,400 externalized targets.
	assert.Less(t, len(assignment.ParamsJSON), 2048)
	assert.NotEmpty(t, assignment.targetPagesFingerprint)

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	exec := newPluginExecution(nil, assignment)

	seenUIDs := make([]string, 0, totalTargets)
	cursor := ""
	pages := 0
	for {
		rawReq, marshalErr := json.Marshal(pluginTargetPageRequest{
			Cursor: cursor,
			Limit:  250,
		})
		require.NoError(t, marshalErr)

		// Each page fits comfortably in a small 128 KiB guest buffer.
		n, page := callPluginHostTargetPageWithRespLen(t, exec, mod, rawReq, 128*1024)
		require.Positive(t, n)
		require.NotNil(t, page)
		assert.Equal(t, totalTargets, page.Total)
		assert.Equal(t, 250, page.Limit)
		pages++

		for _, rawItem := range page.Items {
			var decoded map[string]any
			require.NoError(t, json.Unmarshal(rawItem, &decoded))
			seenUIDs = append(seenUIDs, decoded["uid"].(string))
		}

		if !page.HasMore {
			assert.Empty(t, page.NextCursor)
			break
		}
		assert.NotEmpty(t, page.NextCursor)
		cursor = page.NextCursor
	}

	assert.Equal(t, 10, pages)
	require.Len(t, seenUIDs, totalTargets)
	assert.Equal(t, "sr:device:cam-0001", seenUIDs[0])
	assert.Equal(t, fmt.Sprintf("sr:device:cam-%04d", totalTargets), seenUIDs[totalTargets-1])
}

func TestHostGetTargetPageClampsLimitAndRejectsInvalidCursors(t *testing.T) {
	t.Parallel()

	items := syntheticCameraTargetItems(620)
	hostParamsJSON, err := json.Marshal(map[string]any{
		"schema": pluginTargetPagesSchema,
		"inputs": []map[string]any{
			{"name": "targets", "items": items},
		},
	})
	require.NoError(t, err)

	assignment := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId:   "assign-clamp",
		PluginId:       "axis-camera",
		Capabilities:   []string{pluginCapabilityGetTargetPage},
		HostParamsJson: hostParamsJSON,
	}, logger.NewTestLogger())

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 16)
	exec := newPluginExecution(nil, assignment)

	// Empty request uses default limit (100) and cursor 0.
	n, page := callPluginHostTargetPageWithRespLen(t, exec, mod, nil, 256*1024)
	require.Positive(t, n)
	assert.Equal(t, "0", page.Cursor)
	assert.Equal(t, pluginTargetPageDefaultLimit, page.Limit)
	assert.Len(t, page.Items, pluginTargetPageDefaultLimit)
	assert.Equal(t, "100", page.NextCursor)
	assert.True(t, page.HasMore)
	assert.Equal(t, 620, page.Total)

	// Requested limit > 500 is clamped to 500.
	rawOver, err := json.Marshal(pluginTargetPageRequest{Cursor: "0", Limit: 5000})
	require.NoError(t, err)
	n, clamped := callPluginHostTargetPageWithRespLen(t, exec, mod, rawOver, 512*1024)
	require.Positive(t, n)
	assert.Equal(t, pluginTargetPageMaxLimit, clamped.Limit)
	assert.Len(t, clamped.Items, pluginTargetPageMaxLimit)
	assert.Equal(t, "500", clamped.NextCursor)
	assert.True(t, clamped.HasMore)

	// Final partial page returns remaining 120 items and has_more=false.
	rawFinal, err := json.Marshal(pluginTargetPageRequest{Cursor: "500", Limit: 500})
	require.NoError(t, err)
	n, finalPage := callPluginHostTargetPageWithRespLen(t, exec, mod, rawFinal, 256*1024)
	require.Positive(t, n)
	assert.Len(t, finalPage.Items, 120)
	assert.Empty(t, finalPage.NextCursor)
	assert.False(t, finalPage.HasMore)

	// Invalid cursors and negative limit are rejected with pluginErrInvalid.
	for _, invalid := range []pluginTargetPageRequest{
		{Cursor: "-1", Limit: 10},
		{Cursor: "abc", Limit: 10},
		{Cursor: " 10", Limit: 10},
		{Cursor: "+10", Limit: 10},
		{Cursor: "620", Limit: 10},
		{Cursor: "9999", Limit: 10},
		{Cursor: "0", Limit: -5},
	} {
		raw, marshalErr := json.Marshal(invalid)
		require.NoError(t, marshalErr)
		code, resp := callPluginHostTargetPageWithRespLen(t, exec, mod, raw, 64*1024)
		assert.Equal(t, pluginErrInvalid, code, "request %+v", invalid)
		assert.Nil(t, resp)
	}

	// Malformed JSON request fails with pluginErrInvalid.
	code, _ := callPluginHostTargetPageWithRespLen(t, exec, mod, []byte("{bad"), 64*1024)
	assert.Equal(t, pluginErrInvalid, code)

	// Undersized guest response buffer fails with pluginErrTooLarge.
	rawSmallBuf, err := json.Marshal(pluginTargetPageRequest{Cursor: "0", Limit: 50})
	require.NoError(t, err)
	tooSmallCode, _ := callPluginHostTargetPageWithRespLen(t, exec, mod, rawSmallBuf, 64)
	assert.Equal(t, pluginErrTooLarge, tooSmallCode)
}

func TestHostGetTargetPageFallsBackToInlinePluginInputsAndFiltersByInputName(t *testing.T) {
	t.Parallel()

	inlineParams, err := json.Marshal(map[string]any{
		"schema":         pluginInputsSchemaV1,
		"policy_id":      "policy-inline",
		"policy_version": 2,
		"agent_id":       "agent-a",
		"generated_at":   "2026-12-21T16:00:00Z",
		"inputs": []map[string]any{
			{
				"name":        "cameras",
				"entity":      "devices",
				"query":       "in:devices vendor:AXIS",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  strings.Repeat("b", 64),
				"items":       syntheticCameraTargetItems(3),
			},
			{
				"name":        "switches",
				"entity":      "devices",
				"query":       "in:devices type:switch",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  strings.Repeat("c", 64),
				"items": []map[string]any{
					{"uid": "sr:device:sw-01", "ip": "198.51.100.10"},
				},
			},
		},
	})
	require.NoError(t, err)

	// Directly constructed assignment (no host_params_json, inline ParamsJSON only).
	assignment := &pluginAssignment{
		AssignmentID: "assign-inline",
		PluginID:     "axis-camera",
		Capabilities: map[string]bool{
			"get_config":                  true,
			pluginCapabilityGetTargetPage: true,
		},
		ParamsJSON: inlineParams,
	}

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	exec := newPluginExecution(nil, assignment)

	// Unfiltered returns all 4 items across both inputs.
	rawAll, err := json.Marshal(pluginTargetPageRequest{Limit: 10})
	require.NoError(t, err)
	n, allPage := callPluginHostTargetPageWithRespLen(t, exec, mod, rawAll, 64*1024)
	require.Positive(t, n)
	assert.Equal(t, 4, allPage.Total)
	assert.Len(t, allPage.Items, 4)
	assert.False(t, allPage.HasMore)

	// Filtered by input_name returns only matching input items.
	rawFiltered, err := json.Marshal(pluginTargetPageRequest{Limit: 10, InputName: "switches"})
	require.NoError(t, err)
	n, filtered := callPluginHostTargetPageWithRespLen(t, exec, mod, rawFiltered, 64*1024)
	require.Positive(t, n)
	assert.Equal(t, 1, filtered.Total)
	require.Len(t, filtered.Items, 1)

	var sw map[string]any
	require.NoError(t, json.Unmarshal(filtered.Items[0], &sw))
	assert.Equal(t, "sr:device:sw-01", sw["uid"])

	// Unknown input_name returns empty page for cursor "" and rejects non-zero cursor.
	rawUnknown, err := json.Marshal(pluginTargetPageRequest{InputName: "missing"})
	require.NoError(t, err)
	n, emptyPage := callPluginHostTargetPageWithRespLen(t, exec, mod, rawUnknown, 64*1024)
	require.Positive(t, n)
	assert.Equal(t, 0, emptyPage.Total)
	assert.Empty(t, emptyPage.Items)
	assert.False(t, emptyPage.HasMore)

	rawUnknownCursor, err := json.Marshal(pluginTargetPageRequest{Cursor: "1", InputName: "missing"})
	require.NoError(t, err)
	code, _ := callPluginHostTargetPageWithRespLen(t, exec, mod, rawUnknownCursor, 64*1024)
	assert.Equal(t, pluginErrInvalid, code)
}

func TestAssignmentGenerationTracksTargetPagesChanges(t *testing.T) {
	t.Parallel()

	makeAssignment := func(count int) *pluginAssignment {
		hostParams, err := json.Marshal(map[string]any{
			"schema": pluginTargetPagesSchema,
			"inputs": []map[string]any{
				{"name": "targets", "items": syntheticCameraTargetItems(count)},
			},
		})
		require.NoError(t, err)
		return newPluginAssignment(&proto.PluginAssignmentConfig{
			AssignmentId:   "assign-fp",
			PluginId:       "axis-camera",
			Capabilities:   []string{pluginCapabilityGetTargetPage},
			ParamsJson:     []byte(`{"schema":"serviceradar.plugin_inputs.v1","inputs":[]}`),
			HostParamsJson: hostParams,
		}, logger.NewTestLogger())
	}

	a1 := makeAssignment(5)
	a2 := makeAssignment(5)
	a3 := makeAssignment(6)

	assert.Equal(t, a1.generation, a2.generation)
	assert.NotEqual(t, a1.generation, a3.generation)
}

func TestAssignmentExternalizesOversizedInlineParamsForGetTargetPage(t *testing.T) {
	t.Parallel()

	// Build an inline serviceradar.plugin_inputs.v1 payload > 2 MiB to confirm
	// that newPluginAssignment strips inline items out of ParamsJSON so
	// get_config fits in Wasm linear memory while get_target_page streams them.
	const totalTargets = 1200
	items := make([]map[string]any, 0, totalTargets)
	padding := strings.Repeat("x", 1800)
	for i := range totalTargets {
		items = append(items, map[string]any{
			"uid":     fmt.Sprintf("sr:device:big-%04d", i+1),
			"ip":      fmt.Sprintf("203.0.113.%d", (i%250)+1),
			"padding": padding,
		})
	}

	rawInline, err := json.Marshal(map[string]any{
		"schema":         pluginInputsSchemaV1,
		"policy_id":      "policy-oversized",
		"policy_version": 1,
		"agent_id":       "agent-big",
		"generated_at":   "2026-12-21T16:00:00Z",
		"inputs": []map[string]any{
			{
				"name":        "targets",
				"entity":      "devices",
				"query":       "in:devices",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  strings.Repeat("d", 64),
				"items":       items,
			},
		},
	})
	require.NoError(t, err)
	require.Greater(t, len(rawInline), pluginMaxPayloadBytes)

	assignment := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId: "assign-oversized",
		PluginId:     "axis-camera",
		Capabilities: []string{"get_config", pluginCapabilityGetTargetPage},
		ParamsJson:   rawInline,
	}, logger.NewTestLogger())

	assert.Less(t, len(assignment.ParamsJSON), 2048)

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 16)
	exec := newPluginExecution(nil, assignment)

	// get_config now succeeds inside a small buffer.
	cfgLen := exec.hostGetConfig(t.Context(), mod, 0, 4096)
	require.Positive(t, cfgLen)

	// And get_target_page streams all 1,200 items cleanly.
	seen := 0
	cursor := ""
	for {
		reqBytes, marshalErr := json.Marshal(pluginTargetPageRequest{Cursor: cursor, Limit: 200})
		require.NoError(t, marshalErr)
		n, page := callPluginHostTargetPageWithRespLen(t, exec, mod, reqBytes, 512*1024)
		require.Positive(t, n)
		assert.Equal(t, totalTargets, page.Total)
		seen += len(page.Items)
		if !page.HasMore {
			break
		}
		cursor = page.NextCursor
	}
	assert.Equal(t, totalTargets, seen)
}

func TestHostGetTargetPageFailsClosedOnMissingOrMismatchedExternalEnvelope(t *testing.T) {
	t.Parallel()

	compactParams, err := json.Marshal(map[string]any{
		"schema":         pluginInputsSchemaV1,
		"policy_id":      "policy-fleet-cam",
		"policy_version": 1,
		"agent_id":       "agent-site-01",
		"generated_at":   "2026-12-21T16:00:00Z",
		"inputs": []map[string]any{
			{
				"name":        "targets",
				"entity":      "devices",
				"query":       "in:devices vendor:AXIS",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash":  strings.Repeat("a", 64),
				"delivery":    pluginTargetDeliveryPaginated,
				"item_count":  2400,
				"items":       []any{},
			},
		},
	})
	require.NoError(t, err)

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	reqBytes, err := json.Marshal(pluginTargetPageRequest{Limit: 100})
	require.NoError(t, err)

	// 1) Compact params declare 2,400 paginated targets, but host_params_json is absent.
	missingHost := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId: "assign-missing-host",
		PluginId:     "axis-camera",
		Capabilities: []string{"get_config", pluginCapabilityGetTargetPage},
		ParamsJson:   compactParams,
	}, logger.NewTestLogger())
	require.Error(t, missingHost.targetPagesErr)

	code, resp := callPluginHostTargetPageWithRespLen(t, newPluginExecution(nil, missingHost), mod, reqBytes, 64*1024)
	assert.Equal(t, pluginErrInternal, code)
	assert.Nil(t, resp)

	// 2) Host envelope item count disagrees with compact params item_count.
	mismatchedCountHost, err := json.Marshal(map[string]any{
		"schema": pluginTargetPagesSchema,
		"inputs": []map[string]any{
			{
				"name":       "targets",
				"chunk_hash": strings.Repeat("a", 64),
				"item_count": 3,
				"items":      syntheticCameraTargetItems(3),
			},
		},
	})
	require.NoError(t, err)

	mismatchCount := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId:   "assign-mismatch-count",
		PluginId:       "axis-camera",
		Capabilities:   []string{"get_config", pluginCapabilityGetTargetPage},
		ParamsJson:     compactParams,
		HostParamsJson: mismatchedCountHost,
	}, logger.NewTestLogger())
	require.Error(t, mismatchCount.targetPagesErr)

	code, resp = callPluginHostTargetPageWithRespLen(t, newPluginExecution(nil, mismatchCount), mod, reqBytes, 64*1024)
	assert.Equal(t, pluginErrInternal, code)
	assert.Nil(t, resp)

	// 3) Host envelope input name disagrees with compact params input name.
	mismatchedNameHost, err := json.Marshal(map[string]any{
		"schema": pluginTargetPagesSchema,
		"inputs": []map[string]any{
			{
				"name":       "wrong_name",
				"chunk_hash": strings.Repeat("a", 64),
				"items":      syntheticCameraTargetItems(2400),
			},
		},
	})
	require.NoError(t, err)

	mismatchName := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId:   "assign-mismatch-name",
		PluginId:       "axis-camera",
		Capabilities:   []string{"get_config", pluginCapabilityGetTargetPage},
		ParamsJson:     compactParams,
		HostParamsJson: mismatchedNameHost,
	}, logger.NewTestLogger())
	require.Error(t, mismatchName.targetPagesErr)

	code, resp = callPluginHostTargetPageWithRespLen(t, newPluginExecution(nil, mismatchName), mod, reqBytes, 64*1024)
	assert.Equal(t, pluginErrInternal, code)
	assert.Nil(t, resp)
}

func TestHostGetTargetPageShrinksPageToFitBufferWithoutStalling(t *testing.T) {
	t.Parallel()

	const totalTargets = 12
	payloadPad := strings.Repeat("p", 8000)
	items := make([]map[string]any, 0, totalTargets)
	for i := range totalTargets {
		items = append(items, map[string]any{
			"uid":     fmt.Sprintf("sr:device:large-%02d", i+1),
			"ip":      fmt.Sprintf("198.51.100.%d", i+1),
			"padding": payloadPad,
		})
	}

	hostParamsJSON, err := json.Marshal(map[string]any{
		"schema": pluginTargetPagesSchema,
		"inputs": []map[string]any{
			{"name": "targets", "item_count": totalTargets, "items": items},
		},
	})
	require.NoError(t, err)

	assignment := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId:   "assign-shrink",
		PluginId:       "axis-camera",
		Capabilities:   []string{pluginCapabilityGetTargetPage},
		HostParamsJson: hostParamsJSON,
	}, logger.NewTestLogger())

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, 8)
	exec := newPluginExecution(nil, assignment)

	// Ask for limit=500 into a 24 KiB buffer: each item is ~8 KiB so the host
	// packs ~2 items per call and advances next_cursor until all 12 are read.
	var seen []string
	cursor := ""
	pages := 0
	for {
		reqBytes, marshalErr := json.Marshal(pluginTargetPageRequest{Cursor: cursor, Limit: 500})
		require.NoError(t, marshalErr)

		n, page := callPluginHostTargetPageWithRespLen(t, exec, mod, reqBytes, 24*1024)
		require.Positive(t, n)
		require.NotEmpty(t, page.Items)
		assert.Less(t, len(page.Items), totalTargets)
		pages++
		for _, raw := range page.Items {
			var decoded map[string]any
			require.NoError(t, json.Unmarshal(raw, &decoded))
			seen = append(seen, decoded["uid"].(string))
		}
		if !page.HasMore {
			break
		}
		cursor = page.NextCursor
	}
	assert.Greater(t, pages, 1)
	assert.Len(t, seen, totalTargets)
}

func TestPrepareTargetPagesRequiresExactSchemaAndCapability(t *testing.T) {
	t.Parallel()

	// Unrelated plugin config carrying an "inputs" key must not be parsed or rewritten.
	unrelatedParams := []byte(`{"schema":"custom.plugin.v1","inputs":[{"name":"targets","delivery":"paginated","items":[{"uid":"sr:device:1"}]}]}`)

	unrelated := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId: "assign-unrelated",
		PluginId:     "custom-plugin",
		Capabilities: []string{"get_config", pluginCapabilityGetTargetPage},
		ParamsJson:   unrelatedParams,
	}, logger.NewTestLogger())
	assert.Nil(t, unrelated.targetPages)
	assert.NoError(t, unrelated.targetPagesErr)
	assert.Equal(t, unrelatedParams, unrelated.ParamsJSON)

	// Legacy assignment without get_target_page short-circuits prepareTargetPages completely.
	legacyInline, err := json.Marshal(map[string]any{
		"schema": pluginInputsSchemaV1,
		"inputs": []map[string]any{
			{"name": "targets", "items": syntheticCameraTargetItems(5)},
		},
	})
	require.NoError(t, err)

	legacy := newPluginAssignment(&proto.PluginAssignmentConfig{
		AssignmentId: "assign-legacy",
		PluginId:     "axis-camera",
		Capabilities: []string{"get_config", "submit_result"},
		ParamsJson:   legacyInline,
	}, logger.NewTestLogger())
	assert.Nil(t, legacy.targetPages)
	assert.NoError(t, legacy.targetPagesErr)
	assert.Equal(t, legacyInline, legacy.ParamsJSON)
}
