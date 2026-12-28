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
	otlp "go.opentelemetry.io/proto/otlp/common/v1"
	"google.golang.org/protobuf/proto"

	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

func TestTelemetryFieldsOnTheEdgeRecord(t *testing.T) {
	body := []byte(`{"time":1812456000123456789,"message":"sample","attrs":{"labels":[null,0,true,1.25,-9223372036854775809,18446744073709551617]},"counter":18446744073709551615}`)
	for _, kind := range []addonpb.TelemetryPayloadKind{addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT, addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTEL_LOG} {
		item := telemetryEdgeItem{producerType: "plugin", producerID: "assignment", batch: &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{{PayloadKind: kind, Payload: body}}}}
		batch, dropped := stampTelemetryBatch(item)
		require.Zero(t, dropped)
		require.Equal(t, body, item.batch.Records[0].Payload)
		require.Empty(t, item.batch.Records[0].Metadata)
		got := batch.Records[0]
		require.Equal(t, "otlp.kvlist.v1", got.Metadata["serviceradar.payload_codec"])
		var kv otlp.KeyValueList
		require.NoError(t, proto.Unmarshal(got.Payload, &kv))
		require.Len(t, kv.Values, 4)
		require.Equal(t, "time", kv.Values[3].Key)
		require.Equal(t, int64(1812456000123456789), kv.Values[3].Value.GetIntValue())
		require.Equal(t, "18446744073709551615", kv.Values[1].Value.GetStringValue())
		require.Equal(t, "sample", kv.Values[2].Value.GetStringValue())
		parts := kv.Values[0].Value.GetKvlistValue().Values[0].Value.GetArrayValue().Values
		require.Len(t, parts, 6)
		require.Nil(t, parts[0].Value)
		require.IsType(t, &otlp.AnyValue_IntValue{}, parts[1].Value)
		require.True(t, parts[2].GetBoolValue())
		require.InDelta(t, 1.25, parts[3].GetDoubleValue(), 0)
		require.Equal(t, "-9223372036854775809", parts[4].GetStringValue())
		require.Equal(t, "18446744073709551617", parts[5].GetStringValue())
		again, _ := stampTelemetryBatch(item)
		require.Equal(t, got.Payload, again.Records[0].Payload)
	}
}

func TestTelemetryFieldsKeepNativeBytesAndCountInvalidRecords(t *testing.T) {
	native := []byte("\x0a\x09\x0a\x02id\x12\x03\x0a\x01a")
	record := func(codec string, payload []byte) *addonpb.TelemetryRecord {
		return &addonpb.TelemetryRecord{
			PayloadKind: addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
			Metadata:    map[string]string{fieldsCodecKey: codec}, Payload: payload,
		}
	}
	batch, dropped := stampTelemetryBatch(telemetryEdgeItem{
		producerType: "addon", producerID: "powerdns",
		batch: &addonpb.TelemetryBatch{Records: []*addonpb.TelemetryRecord{
			record(fieldsCodec, native[:len(native)-1]),
			record(fieldsCodec, native),
			record("unknown", native),
			record(fieldsCodec, []byte(`{"id":"a"}`)),
			record("", []byte(`{"id":"a"}{}`)),
			record("", []byte(`42`)),
		}},
	})
	require.Equal(t, 5, dropped)
	require.Len(t, batch.Records, 1)
	require.Equal(t, native, batch.Records[0].Payload)
}
