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

// Package telemetryfields encodes dynamic report fields for JetStream.
package telemetryfields

import (
	"encoding/json"
	"errors"
	"maps"
	"math"
	"slices"
	"strconv"
	"strings"

	otlp "go.opentelemetry.io/proto/otlp/common/v1"
	"google.golang.org/protobuf/proto"
)

// Marshal returns a deterministic OTLP KeyValueList. Unsupported values are
// rejected instead of serializing arbitrary objects as text.
func Marshal(fields map[string]any) ([]byte, bool) {
	if len(fields) == 0 {
		return nil, false
	}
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
	case int32:
		field.Value = &otlp.AnyValue_IntValue{IntValue: int64(x)}
	case float64:
		if math.IsNaN(x) || math.IsInf(x, 0) {
			return nil, false
		}
		field.Value = &otlp.AnyValue_DoubleValue{DoubleValue: x}
	case json.Number:
		if i, err := x.Int64(); err == nil {
			field.Value = &otlp.AnyValue_IntValue{IntValue: i}
		} else if errors.Is(err, strconv.ErrRange) && !strings.ContainsAny(x.String(), ".eE") {
			field.Value = &otlp.AnyValue_StringValue{StringValue: x.String()}
		} else if f, err := x.Float64(); err == nil && !math.IsNaN(f) && !math.IsInf(f, 0) {
			field.Value = &otlp.AnyValue_DoubleValue{DoubleValue: f}
		} else {
			return nil, false
		}
	case []any:
		return array(x, depth)
	case []string:
		return array(x, depth)
	case []map[string]any:
		return array(x, depth)
	case map[string]string:
		fields := make(map[string]any, len(x))
		for key, val := range x {
			fields[key] = val
		}
		return fieldValue(fields, depth)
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
func array[T any](rows []T, depth int) (*otlp.AnyValue, bool) {
	values := make([]*otlp.AnyValue, len(rows))
	for i, item := range rows {
		part, ok := fieldValue(item, depth+1)
		if !ok {
			return nil, false
		}
		values[i] = part
	}
	return &otlp.AnyValue{Value: &otlp.AnyValue_ArrayValue{ArrayValue: &otlp.ArrayValue{Values: values}}}, true
}
