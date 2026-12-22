/*
 * Copyright 2025 Carver Automation Corporation.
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
	"image"
	"image/jpeg"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/proto"
)

// syntheticJPEG encodes generated noise, so its size grows with side.
func syntheticJPEG(t *testing.T, side int) []byte {
	t.Helper()

	picture := image.NewGray(image.Rect(0, 0, side, side))
	noise := uint32(1)
	for i := range picture.Pix {
		noise = noise*1664525 + 1013904223
		picture.Pix[i] = byte(noise >> 24)
	}
	var out bytes.Buffer
	require.NoError(t, jpeg.Encode(&out, picture, nil))
	return out.Bytes()
}

func snapshotDocument(t *testing.T, fields map[string]string) []byte {
	t.Helper()

	fields["schema"] = "serviceradar.camera_snapshot.v1"
	document, err := json.Marshal(fields)
	require.NoError(t, err)
	return document
}

func TestDecodeCameraSnapshot(t *testing.T) {
	t.Parallel()

	still := syntheticJPEG(t, 32)
	oversize := syntheticJPEG(t, 1024)
	require.Greater(t, len(oversize), maxCameraSnapshotBytes)
	encode := base64.StdEncoding.EncodeToString

	// The header of a real still with its scan cut out: every marker a quick
	// check reads is present, but there is no picture.
	scan := bytes.Index(still, []byte{0xFF, 0xDA})
	require.Positive(t, scan)
	headerOnly := append(bytes.Clone(still[:scan]), 0xFF, 0xD9)

	// The same still whose frame header claims 65535x65535 pixels.
	frame := bytes.Index(still, []byte{0xFF, 0xC0})
	require.Positive(t, frame)
	huge := bytes.Clone(still)
	copy(huge[frame+5:frame+9], []byte{0xFF, 0xFF, 0xFF, 0xFF})

	cases := []struct {
		name      string
		result    []byte
		wantImage []byte
		wantClass string
	}{
		{name: "image", result: snapshotDocument(t, map[string]string{"image_base64": encode(still)}), wantImage: still},
		{
			name:      "padding after the end marker is dropped",
			result:    snapshotDocument(t, map[string]string{"image_base64": encode(append(bytes.Clone(still), 0, 0, 0))}),
			wantImage: still,
		},
		{
			name:      "oversize image",
			result:    snapshotDocument(t, map[string]string{"image_base64": encode(oversize)}),
			wantClass: "image_too_large",
		},
		{
			name:      "login page instead of an image",
			result:    snapshotDocument(t, map[string]string{"image_base64": encode([]byte("<html>sign in</html>"))}),
			wantClass: "image_invalid",
		},
		{
			name:      "a header and end marker without the picture",
			result:    snapshotDocument(t, map[string]string{"image_base64": encode(headerOnly)}),
			wantClass: "image_invalid",
		},
		{
			name:      "a frame too large to decode",
			result:    snapshotDocument(t, map[string]string{"image_base64": encode(huge)}),
			wantClass: "image_invalid",
		},
		{
			name:      "reported class",
			result:    snapshotDocument(t, map[string]string{"failure_class": "authentication_failed"}),
			wantClass: "authentication_failed",
		},
		{
			name:      "invented class",
			result:    snapshotDocument(t, map[string]string{"failure_class": "https://viewer:pass@192.0.2.10/"}),
			wantClass: "unknown",
		},
		{name: "older plugin's inventory result", result: []byte(`{"status":"OK"}`), wantClass: "snapshot_unsupported"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got, class := decodeCameraSnapshot(tc.result)
			require.Equal(t, tc.wantClass, class)
			require.Equal(t, tc.wantImage, got)
		})
	}
}

func TestCameraSnapshotRunCarriesTheAssignmentParamsAndRequest(t *testing.T) {
	t.Parallel()

	assignment := &pluginAssignment{AssignmentID: "assignment-example", ParamsJSON: []byte(`{"api_key":"invented-key"}`)}
	result := snapshotDocument(t, map[string]string{"failure_class": "source_not_found"})
	var config map[string]any
	_, class := newCameraSnapshotGate().capture(t.Context(), assignment, "camera-vendor-1",
		func(_ context.Context, _ *pluginAssignment, configJSON []byte) ([]byte, error) {
			require.NoError(t, json.Unmarshal(configJSON, &config))
			return result, nil
		})

	require.Equal(t, "source_not_found", class)
	require.Equal(t, map[string]any{
		"api_key": "invented-key",
		"_serviceradar_camera_snapshot_request": map[string]any{
			"schema":           "serviceradar.camera_snapshot_request.v1",
			"vendor_camera_id": "camera-vendor-1",
		},
	}, config)
}

func TestCameraSnapshotAsksAnUnsupportingPluginOnceUntilItChanges(t *testing.T) {
	t.Parallel()

	gate := newCameraSnapshotGate()
	runs := 0
	run := func(context.Context, *pluginAssignment, []byte) ([]byte, error) {
		runs++
		return []byte(`{"status":"OK"}`), nil
	}
	old := &pluginAssignment{AssignmentID: "assignment-example", ContentHash: "hash-old"}
	for range 3 {
		_, class := gate.capture(t.Context(), old, "camera-vendor-1", run)
		require.Equal(t, "snapshot_unsupported", class)
	}
	require.Equal(t, 1, runs)

	// Another assignment running the same module is not asked either.
	sibling := &pluginAssignment{AssignmentID: "assignment-other", ContentHash: "hash-old"}
	_, class := gate.capture(t.Context(), sibling, "camera-vendor-2", run)
	require.Equal(t, "snapshot_unsupported", class)
	require.Equal(t, 1, runs)

	updated := &pluginAssignment{AssignmentID: "assignment-example", ContentHash: "hash-new"}
	_, _ = gate.capture(t.Context(), updated, "camera-vendor-1", run)
	require.Equal(t, 2, runs)

	// A package that declares no content hash is known by its object and version.
	unhashed := &pluginAssignment{
		AssignmentID: "assignment-unhashed", PackageID: "package-example", WasmObject: "plugin-example.wasm", Version: "0.1.0",
	}
	for range 3 {
		_, class := gate.capture(t.Context(), unhashed, "camera-vendor-3", run)
		require.Equal(t, "snapshot_unsupported", class)
	}
	require.Equal(t, 3, runs)

	upgraded := &pluginAssignment{
		AssignmentID: "assignment-unhashed", PackageID: "package-example", WasmObject: "plugin-example.wasm", Version: "0.1.1",
	}
	_, _ = gate.capture(t.Context(), upgraded, "camera-vendor-3", run)
	require.Equal(t, 4, runs)
}

func TestCameraSnapshotConcurrencyAndDeadline(t *testing.T) {
	t.Parallel()

	gate := newCameraSnapshotGate()
	assignment := &pluginAssignment{AssignmentID: "assignment-example"}
	release := make(chan struct{})
	started := make(chan struct{}, maxConcurrentCameraSnapshots)
	done := make(chan string, maxConcurrentCameraSnapshots)
	result := snapshotDocument(t, map[string]string{"failure_class": "connect_failed"})
	for range maxConcurrentCameraSnapshots {
		go func() {
			_, class := gate.capture(t.Context(), assignment, "camera-vendor-1",
				func(context.Context, *pluginAssignment, []byte) ([]byte, error) {
					started <- struct{}{}
					<-release
					return result, nil
				})
			done <- class
		}()
	}
	for range maxConcurrentCameraSnapshots {
		<-started
	}

	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	var ran atomic.Bool
	_, class := gate.capture(ctx, assignment, "camera-vendor-2",
		func(context.Context, *pluginAssignment, []byte) ([]byte, error) {
			ran.Store(true)
			return nil, nil
		})
	require.Equal(t, "start_deadline_exceeded", class)
	require.False(t, ran.Load())

	close(release)
	for range maxConcurrentCameraSnapshots {
		require.Equal(t, "connect_failed", <-done)
	}
}

func TestCameraSnapshotWithoutAFreePluginSlotIsTheAgentsDelay(t *testing.T) {
	t.Parallel()

	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	_, class := newCameraSnapshotGate().capture(ctx, &pluginAssignment{AssignmentID: "assignment-example"}, "camera-vendor-1",
		func(context.Context, *pluginAssignment, []byte) ([]byte, error) {
			return nil, errPluginAdmissionDenied
		})
	require.Equal(t, "start_deadline_exceeded", class)
}

func TestHandleCameraSnapshotAnswersUnknownAssignment(t *testing.T) {
	t.Parallel()

	stream := &fakeControlStreamClient{}
	loop := &PushLoop{
		logger: createTestLogger(),
		server: &Server{config: &ServerConfig{AgentID: "agent-example"}, pluginManager: newTestPluginManager(t)},
	}
	loop.handleCommand(t.Context(), &proto.CommandRequest{
		CommandId:   "cmd-snapshot-1",
		CommandType: "camera.capture_snapshot",
		PayloadJson: []byte(`{"plugin_assignment_id":"assignment-missing","vendor_camera_id":"camera-vendor-1"}`),
	}, newControlStreamSender(stream))

	result := waitForCommandResult(t, stream, "cmd-snapshot-1")
	require.False(t, result.GetSuccess())
	require.JSONEq(t, `{"failure_class":"source_resolver_unavailable"}`, string(result.GetPayloadJson()))
}
