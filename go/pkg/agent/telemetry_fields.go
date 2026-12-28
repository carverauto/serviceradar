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
	"encoding/json"
	"io"

	"google.golang.org/protobuf/encoding/protowire"

	"github.com/carverauto/serviceradar/go/pkg/telemetryfields"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

const (
	fieldsCodecKey = "serviceradar.payload_codec"
	fieldsCodec    = "otlp.kvlist.v1"
)

// encodeTelemetryFields runs on the private clone, before grant sizing,
// splitting and spool identity assignment. The plugin SDK hands the host
// structured objects. Native producers can supply an encoded KeyValueList.
func encodeTelemetryFields(r *addonpb.TelemetryRecord) bool {
	kind := r.GetPayloadKind()
	if kind != addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OCSF_EVENT &&
		kind != addonpb.TelemetryPayloadKind_TELEMETRY_PAYLOAD_KIND_OTEL_LOG {
		return true
	}
	switch r.GetMetadata()[fieldsCodecKey] {
	case fieldsCodec:
		return isFieldList(r.GetPayload())
	case "":
	default:
		return false
	}
	decoder := json.NewDecoder(bytes.NewReader(r.GetPayload()))
	decoder.UseNumber()
	var fields map[string]any
	if err := decoder.Decode(&fields); err != nil || len(fields) == 0 || decoder.Decode(new(any)) != io.EOF {
		return false
	}
	data, ok := telemetryfields.Marshal(fields)
	if !ok {
		return false
	}
	r.Payload = data
	if r.Metadata == nil {
		r.Metadata = make(map[string]string, 1)
	}
	r.Metadata[fieldsCodecKey] = fieldsCodec
	return true
}

// Validate the outer envelope without allocating a second tree for native
// records. Core validates each nested value as part of metadata enrichment.
func isFieldList(input []byte) bool {
	if len(input) == 0 {
		return false
	}
	for len(input) > 0 {
		tag, kind, n := protowire.ConsumeTag(input)
		if n < 0 || tag != 1 || kind != protowire.BytesType {
			return false
		}
		field, m := protowire.ConsumeBytes(input[n:])
		if m < 0 || len(field) == 0 {
			return false
		}
		input = input[n+m:]
	}
	return true
}
