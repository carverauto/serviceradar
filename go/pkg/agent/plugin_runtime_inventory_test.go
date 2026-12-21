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
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/tetratelabs/wazero/api"
	gproto "google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

func newInventoryBatchHostExecution(
	t *testing.T,
	sp *RecordSpool,
	grantCapability bool,
	memoryPages uint32,
) (*PushLoop, *pluginExecution, api.Module) {
	t.Helper()

	loop := pluginResultsLoop(t, sp)
	if grantCapability {
		pluginResultsCapability(t, loop)
	}

	manager := &PluginManager{
		logger:  logger.NewTestLogger(),
		results: make(chan PluginResult, 16),
	}
	loop.server.pluginManager = manager
	loop.SetEdgePluginResultSpool(sp)

	assignment := &pluginAssignment{
		AssignmentID: "3c9a1f7e-2b4d-4e8a-9c1b-5d6e7f8a9b01",
		PluginID:     "axis-camera",
		PackageID:    "pkg-axis-camera-v2",
		Version:      "2.4.0",
		Name:         "AXIS Camera Fleet",
		ContentHash:  strings.Repeat("cd", 32),
		Capabilities: map[string]bool{
			pluginCapabilityEmitInventoryBatch: true,
			"submit_result":                    true,
		},
	}
	assignment.generation = buildPluginAssignmentGeneration(assignment)

	exec := newPluginExecution(manager, assignment)
	exec.moduleContentHash = strings.Repeat("ef", 32)

	_, mod := newSizedPluginHTTPHostTestExecution(t, pluginPermissions{}, memoryPages)
	return loop, exec, mod
}

func callHostEmitInventoryBatch(
	t *testing.T,
	exec *pluginExecution,
	mod api.Module,
	raw []byte,
) int32 {
	t.Helper()
	require.LessOrEqual(t, len(raw), int(mod.Memory().Size()), "payload exceeds test wasm memory")
	require.True(t, mod.Memory().Write(0, raw), "write inventory batch payload")
	return exec.hostEmitInventoryBatch(t.Context(), mod, 0, uint32(len(raw)))
}

func syntheticCameraDescriptor(idx int) map[string]any {
	octet3 := (idx / 250) + 1
	octet4 := (idx % 250) + 1
	host := fmt.Sprintf("192.0.2.%d", octet4)
	if octet3 > 1 {
		host = fmt.Sprintf("198.51.100.%d", octet4)
	}
	return map[string]any{
		"device_uid":          fmt.Sprintf("sr:camera-synth-%04d", idx),
		"vendor":              "axis",
		"camera_id":           fmt.Sprintf("synth-cam-%04d", idx),
		"display_name":        fmt.Sprintf("Synthetic Gate Camera %04d", idx),
		"source_origin":       fmt.Sprintf("rtsp://%s:554", host),
		"availability_status": "available",
		"stream_profiles": []map[string]any{
			{
				"profile_name":      "main",
				"vendor_profile_id": "main-h264",
				"source_origin":     fmt.Sprintf("rtsp://%s:554", host),
				"rtsp_transport":    "tcp",
				"codec_hint":        "h264",
			},
		},
		"metadata": map[string]any{
			"camera_host": host,
			"zone":        fmt.Sprintf("zone-%02d", octet3),
		},
	}
}

func TestHostEmitInventoryBatchRequiresCapability(t *testing.T) {
	t.Parallel()

	sp := openTestEdgeSpool(t)
	_, exec, mod := newInventoryBatchHostExecution(t, sp, true, 4)
	delete(exec.assignment.Capabilities, pluginCapabilityEmitInventoryBatch)

	raw, err := json.Marshal(map[string]any{
		"camera_descriptors": []any{syntheticCameraDescriptor(1)},
	})
	require.NoError(t, err)

	assert.Equal(t, pluginErrDenied, callHostEmitInventoryBatch(t, exec, mod, raw))
	assert.Empty(t, spooledPluginResultBatches(t, sp))
}

func TestHostEmitInventoryBatchRejectsInvalidAndOversizedPayloads(t *testing.T) {
	t.Parallel()

	sp := openTestEdgeSpool(t)
	_, exec, mod := newInventoryBatchHostExecution(t, sp, true, 48)

	assert.Equal(t, pluginErrInvalid, exec.hostEmitInventoryBatch(t.Context(), mod, 0, 0))
	assert.Equal(t, pluginErrTooLarge, exec.hostEmitInventoryBatch(t.Context(), mod, 0, pluginMaxPayloadBytes+1))

	for name, payload := range map[string]string{
		"invalid json":         `{"camera_descriptors":[`,
		"empty list":           `{"camera_descriptors":[]}`,
		"missing list":         `{"schema":"serviceradar.camera_descriptor.v1"}`,
		"non-object entry":     `{"camera_descriptors":["not-an-object"]}`,
		"null entry":           `{"camera_descriptors":[null]}`,
		"unknown schema":       `{"schema":"serviceradar.unknown.v1","camera_descriptors":[{"camera_id":"c1"}]}`,
		"concatenated batches": `{"camera_descriptors":[{"camera_id":"c1"}]}{"camera_descriptors":[{"camera_id":"c2"}]}`,
		"trailing garbage":     `{"camera_descriptors":[{"camera_id":"c1"}]} junk`,
	} {
		t.Run(name, func(t *testing.T) {
			assert.Equal(t, pluginErrInvalid, callHostEmitInventoryBatch(t, exec, mod, []byte(payload)))
		})
	}

	overLimit := make([]any, pluginInventoryBatchMaxItems+1)
	for i := range overLimit {
		overLimit[i] = map[string]any{"camera_id": fmt.Sprintf("cam-%d", i)}
	}
	overLimitJSON, err := json.Marshal(map[string]any{"camera_descriptors": overLimit})
	require.NoError(t, err)
	assert.Equal(t, pluginErrInvalid, callHostEmitInventoryBatch(t, exec, mod, overLimitJSON))

	assert.Empty(t, spooledPluginResultBatches(t, sp))
}

func TestHostEmitInventoryBatchReturnsInternalWhenGrantUnavailable(t *testing.T) {
	t.Parallel()

	sp := openTestEdgeSpool(t)
	_, exec, mod := newInventoryBatchHostExecution(t, sp, false, 4)

	raw, err := json.Marshal(map[string]any{
		"camera_descriptors": []any{syntheticCameraDescriptor(1)},
	})
	require.NoError(t, err)

	assert.Equal(t, pluginErrInternal, callHostEmitInventoryBatch(t, exec, mod, raw))
	assert.Empty(t, spooledPluginResultBatches(t, sp))
}

func TestHostEmitInventoryBatchStampsAuthoritativeProvenanceOverGuestForgeries(t *testing.T) {
	t.Parallel()

	sp := openTestEdgeSpool(t)
	_, exec, mod := newInventoryBatchHostExecution(t, sp, true, 4)

	raw, err := json.Marshal(map[string]any{
		"schema":        pluginInventoryCameraDescriptorSchema,
		"observed_at":   "2026-12-21T12:00:00Z",
		"assignment_id": "forged-assignment",
		"plugin_id":     "forged-plugin",
		"agent_id":      "forged-agent",
		"generation":    "forged-generation",
		"camera_descriptors": []any{
			syntheticCameraDescriptor(7),
		},
	})
	require.NoError(t, err)

	require.Equal(t, pluginErrOK, callHostEmitInventoryBatch(t, exec, mod, raw))

	batches := spooledPluginResultBatches(t, sp)
	require.Len(t, batches, 1)
	batch := batches[0]

	prov := batch.GetProvenance()
	require.Equal(t, exec.assignment.AssignmentID, prov.GetAssignmentId())
	require.Equal(t, exec.assignment.PluginID, prov.GetPluginId())
	require.Equal(t, exec.assignment.PackageID, prov.GetPluginPackageId())
	require.Equal(t, exec.assignment.Version, prov.GetPluginVersion())
	require.Equal(t, exec.moduleContentHash, prov.GetContentHash())

	require.Len(t, batch.GetResults(), 1)
	item := batch.GetResults()[0]
	assert.Equal(t, pluginInventoryBatchServiceType, item.GetServiceType())
	assert.Equal(t, edgev1.PluginResultStatus_PLUGIN_RESULT_STATUS_OK, item.GetStatus())
	assert.Equal(t, exec.assignment.AssignmentID, item.GetLabels()["assignment_id"])
	assert.Equal(t, exec.assignment.PluginID, item.GetLabels()["plugin_id"])
	assert.Equal(t, sysmonEdgeAgentID, item.GetLabels()["agent_id"])
	assert.Equal(t, "default", item.GetLabels()["partition"])
	assert.Equal(t, exec.assignment.generation, item.GetLabels()["generation"])
	assert.Equal(t, time.Date(2026, 12, 21, 12, 0, 0, 0, time.UTC).UnixNano(), item.GetObservedAtUnixNano())

	require.Len(t, item.GetCameraDescriptors(), 1)
	assert.Equal(t, pluginInventoryCameraDescriptorSchema, item.GetCameraDescriptors()[0].GetSchema())
	assert.Equal(t, uint32(1), item.GetCameraDescriptors()[0].GetSchemaVersion())
}

func TestHostEmitInventoryBatchStreamsLargeFleetAcrossBatchesWithCompactSubmitResult(t *testing.T) {
	t.Parallel()

	sp := openTestEdgeSpool(t)
	loop, exec, mod := newInventoryBatchHostExecution(t, sp, true, 16)

	const (
		totalBatches = 20
		perBatch     = 50
	)
	for b := range totalBatches {
		descriptors := make([]any, 0, perBatch)
		for i := range perBatch {
			descriptors = append(descriptors, syntheticCameraDescriptor(b*perBatch+i))
		}
		raw, err := json.Marshal(map[string]any{
			"camera_descriptors": descriptors,
		})
		require.NoError(t, err)
		require.Less(t, len(raw), pluginMaxPayloadBytes)
		require.Equal(t, pluginErrOK, callHostEmitInventoryBatch(t, exec, mod, raw))
	}

	// Final submit_result carries only a compact fleet summary well under pluginMaxPayloadBytes.
	summaryPayload := []byte(`{"status":"OK","summary":"AXIS fleet sweep complete: 1000 cameras streamed in 20 batches"}`)
	require.Less(t, len(summaryPayload), 1024)
	require.True(t, mod.Memory().Write(0, summaryPayload))
	require.Equal(t, pluginErrOK, exec.hostSubmitResult(t.Context(), mod, 0, uint32(len(summaryPayload))))
	require.True(t, loop.pushPluginResults())

	batches := spooledPluginResultBatches(t, sp)
	seenCameras := make(map[string]struct{}, totalBatches*perBatch)
	inventoryItems := 0
	summaryItems := 0

	for _, batch := range batches {
		require.Equal(t, exec.assignment.AssignmentID, batch.GetProvenance().GetAssignmentId())
		for _, item := range batch.GetResults() {
			switch item.GetServiceType() {
			case pluginInventoryBatchServiceType:
				inventoryItems++
				for _, entry := range item.GetCameraDescriptors() {
					var desc map[string]any
					require.NoError(t, json.Unmarshal(entry.GetPayloadJson(), &desc))
					camID, _ := desc["camera_id"].(string)
					require.NotEmpty(t, camID)
					seenCameras[camID] = struct{}{}
				}
			case "plugin":
				summaryItems++
				assert.Contains(t, item.GetSummary(), "1000 cameras streamed")
			default:
				t.Fatalf("unexpected service_type %q", item.GetServiceType())
			}
		}
	}

	assert.Equal(t, totalBatches, inventoryItems)
	assert.Equal(t, 1, summaryItems)
	assert.Len(t, seenCameras, totalBatches*perBatch)
}

func TestHostEmitInventoryBatchSplitsLargeBatchAcrossEdgeRecordParts(t *testing.T) {
	t.Parallel()

	sp := openTestEdgeSpool(t)
	_, exec, mod := newInventoryBatchHostExecution(t, sp, true, 48)

	// Build 40 descriptors x ~24 KiB (~960 KiB total): well below the 2 MiB
	// pluginMaxPayloadBytes host ABI ceiling, yet larger than one ~512 KiB
	// durable EdgeRecordV1 body, forcing multi-part splitting.
	padding := strings.Repeat("x", 24*1024)
	descriptors := make([]any, 0, 40)
	for i := range 40 {
		desc := syntheticCameraDescriptor(i)
		desc["metadata"].(map[string]any)["pad"] = padding
		descriptors = append(descriptors, desc)
	}
	raw, err := json.Marshal(map[string]any{"camera_descriptors": descriptors})
	require.NoError(t, err)
	require.Greater(t, len(raw), edgePluginResultsMaxPayloadBytes)
	require.Less(t, len(raw), pluginMaxPayloadBytes)

	require.Equal(t, pluginErrOK, callHostEmitInventoryBatch(t, exec, mod, raw))

	batches := spooledPluginResultBatches(t, sp)
	require.GreaterOrEqual(t, len(batches), 2, "large batch must split across multiple durable edge records")

	totalDescriptors := 0
	for _, batch := range batches {
		require.Equal(t, exec.assignment.AssignmentID, batch.GetProvenance().GetAssignmentId())
		require.Len(t, batch.GetResults(), 1)
		totalDescriptors += len(batch.GetResults()[0].GetCameraDescriptors())
	}
	assert.Equal(t, 40, totalDescriptors)

	// A single descriptor exceeding the durable edge record ceiling must fail
	// cleanly with pluginErrTooLarge without appending partial records.
	beforeCount := len(batches)
	hugeDesc := syntheticCameraDescriptor(999)
	hugeDesc["metadata"].(map[string]any)["pad"] = strings.Repeat("z", edgePluginResultsMaxPayloadBytes+64*1024)
	hugeRaw, err := json.Marshal(map[string]any{"camera_descriptors": []any{hugeDesc}})
	require.NoError(t, err)
	require.Less(t, len(hugeRaw), pluginMaxPayloadBytes)

	assert.Equal(t, pluginErrTooLarge, callHostEmitInventoryBatch(t, exec, mod, hugeRaw))
	assert.Len(t, spooledPluginResultBatches(t, sp), beforeCount)
}

// The streamed inventory fixture shared with core's WasmPluginResult projector
// test: the record bodies the host spools for two emit_inventory_batch calls.
// Core projects them into Camera.InventoryIngestor and checks the camera
// identities, reduced profiles and host-derived routing. Regenerate with
// EDGE_GOLDEN_UPDATE=1.
var pluginInventoryStreamFixtures = []string{
	"plugin_inventory_stream_part1_body.bin",
	"plugin_inventory_stream_part2_body.bin",
}

func TestHostEmitInventoryBatchCoreFixture(t *testing.T) {
	sp := openTestEdgeSpool(t)
	_, exec, mod := newInventoryBatchHostExecution(t, sp, true, 4)

	for part := range pluginInventoryStreamFixtures {
		descriptors := make([]any, 0, 2)
		for i := range 2 {
			idx := part*2 + i + 1
			descriptors = append(descriptors, map[string]any{
				"device_uid":        fmt.Sprintf("sr:camera-fixture-%02d", idx),
				"vendor":            "axis",
				"camera_id":         fmt.Sprintf("fixture-cam-%02d", idx),
				"display_name":      fmt.Sprintf("Fixture Camera %02d", idx),
				"assigned_agent_id": "agent-forged",
				"gateway_id":        "gateway-forged",
				"stream_profiles": []map[string]any{{
					"profile_name":        "main",
					"vendor_profile_id":   "main-h264",
					"source_url_override": fmt.Sprintf("rtsps://192.0.2.%d:7441/FixtureToken%02d", 20+idx, idx),
					"rtsp_transport":      "tcp",
				}},
			})
		}
		raw, err := json.Marshal(map[string]any{
			"schema":             pluginInventoryCameraDescriptorSchema,
			"observed_at":        "2026-12-21T12:00:00Z",
			"camera_descriptors": descriptors,
		})
		require.NoError(t, err)
		require.Equal(t, pluginErrOK, callHostEmitInventoryBatch(t, exec, mod, raw))
	}

	stored, err := sp.Unresolved()
	require.NoError(t, err)
	require.Len(t, stored, len(pluginInventoryStreamFixtures))
	for i, s := range stored {
		record := &edgev1.EdgeRecordV1{}
		require.NoError(t, gproto.Unmarshal(s.Body, record))
		agentGolden(t, pluginInventoryStreamFixtures[i], recordBody(t, record))
	}
}
