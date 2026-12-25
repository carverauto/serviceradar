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
	"testing"

	"github.com/stretchr/testify/require"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

func TestPluginEventsRequestDeliveryAndOtherTelemetryWaits(t *testing.T) {
	logRecord := &addonpb.TelemetryRecord{
		PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
		Payload:     []byte(`{"body":"poll finished"}`),
	}
	for _, tc := range []struct {
		name    string
		records []*addonpb.TelemetryRecord
		want    int
	}{
		{"event", []*addonpb.TelemetryRecord{ocsfTelemetryRecord(`{"class_uid":4003}`)}, 1},
		{"event among logs", []*addonpb.TelemetryRecord{logRecord, ocsfTelemetryRecord(`{"class_uid":4003}`)}, 1},
		{"log", []*addonpb.TelemetryRecord{logRecord}, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			sp := openTestEdgeSpool(t)
			loop := telemetryLoop(t, sp)
			telemetryCapability(t, loop)

			// Two signals before the sender looks ask for one delivery.
			for range 2 {
				require.NoError(t, loop.admitPluginTelemetry(PluginSignalTelemetry{
					AssignmentID: "assignment-9", PluginID: "plugin-9",
					Batch: &addonpb.TelemetryBatch{Records: tc.records},
				}))
			}

			requests := 0
			for _, lane := range sp.DeliveryLanes() {
				requests += len(sp.DeliveryRequested(lane))
			}
			require.Equal(t, tc.want, requests)
			require.Len(t, spooledTelemetryBatches(t, sp), 2, "the records are stored either way")
		})
	}
}
