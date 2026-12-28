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
	"maps"
	"slices"
	"strings"

	otlp "go.opentelemetry.io/proto/otlp/common/v1"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"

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
	data, ok := marshalFieldList(fields)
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

func marshalFieldList(fields map[string]any) ([]byte, bool) {
	list, ok := fieldList(fields, 0)
	if !ok {
		return nil, false
	}
	data, err := proto.Marshal(list)
	return data, err == nil
}

func fieldList(fields map[string]any, depth int) (*otlp.KeyValueList, bool) {
	out := &otlp.KeyValueList{Values: make([]*otlp.KeyValue, 0, len(fields))}
	// A record rebuilt after a retry must have the same bytes.
	for _, name := range slices.Sorted(maps.Keys(fields)) {
		v, ok := fieldValue(fields[name], depth+1)
		if name == "" || !ok {
			return nil, false
		}
		out.Values = append(out.Values, &otlp.KeyValue{Key: name, Value: v})
	}
	return out, true
}

func fieldValue(v any, depth int) (*otlp.AnyValue, bool) {
	if depth > 32 {
		return nil, false
	}
	field := &otlp.AnyValue{}
	switch x := v.(type) {
	case nil:
	case bool:
		field.Value = &otlp.AnyValue_BoolValue{BoolValue: x}
	case string:
		field.Value = &otlp.AnyValue_StringValue{StringValue: x}
	case int:
		field.Value = &otlp.AnyValue_IntValue{IntValue: int64(x)}
	case int64:
		field.Value = &otlp.AnyValue_IntValue{IntValue: x}
	case json.Number:
		if i, err := x.Int64(); err == nil {
			field.Value = &otlp.AnyValue_IntValue{IntValue: i}
		} else if !strings.ContainsAny(x.String(), ".eE") {
			field.Value = &otlp.AnyValue_StringValue{StringValue: x.String()}
		} else if f, err := x.Float64(); err == nil {
			field.Value = &otlp.AnyValue_DoubleValue{DoubleValue: f}
		} else {
			return nil, false
		}
	case []any:
		a := &otlp.ArrayValue{Values: make([]*otlp.AnyValue, len(x))}
		for i, item := range x {
			part, ok := fieldValue(item, depth+1)
			if !ok {
				return nil, false
			}
			a.Values[i] = part
		}
		field.Value = &otlp.AnyValue_ArrayValue{ArrayValue: a}
	case map[string]any:
		if x == nil {
			return field, true
		}
		fields, ok := fieldList(x, depth)
		if !ok {
			return nil, false
		}
		field.Value = &otlp.AnyValue_KvlistValue{KvlistValue: fields}
	default:
		return nil, false
	}
	return field, true
}
