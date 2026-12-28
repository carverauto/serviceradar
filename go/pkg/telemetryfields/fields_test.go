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

package telemetryfields

import (
	"bytes"
	"encoding/json"
	"math"
	"testing"

	otlp "go.opentelemetry.io/proto/otlp/common/v1"
	"google.golang.org/protobuf/proto"
)

func TestMarshalPreservesScalarKindsAndEmptyValues(t *testing.T) {
	fields := map[string]any{
		"nested":  []any{nil, false, "", int64(9_007_199_254_740_993), json.Number("1.25"), map[string]any{}, []any{}},
		"counter": json.Number("18446744073709551615"),
		"typed":   []any{int32(7), float64(2.5), []string{"a"}, []map[string]any{{"k": "v"}}, map[string]string{"m": "n"}},
	}
	encoded, ok := Marshal(fields)
	if !ok {
		t.Fatal("valid values rejected")
	}
	var decoded otlp.KeyValueList
	if err := proto.Unmarshal(encoded, &decoded); err != nil {
		t.Fatal(err)
	}
	if len(decoded.Values) != 3 || decoded.Values[0].Key != "counter" ||
		decoded.Values[0].Value.GetStringValue() != "18446744073709551615" || decoded.Values[1].Key != "nested" ||
		decoded.Values[2].Key != "typed" {
		t.Fatalf("unexpected fields: %v", &decoded)
	}
	values := decoded.Values[1].Value.GetArrayValue().GetValues()
	if len(values) != 7 || values[0].Value != nil || values[3].GetIntValue() != 9_007_199_254_740_993 ||
		values[4].GetDoubleValue() != 1.25 || values[5].GetKvlistValue() == nil || values[6].GetArrayValue() == nil {
		t.Fatalf("unexpected values: %v", values)
	}
	if b, ok := values[1].Value.(*otlp.AnyValue_BoolValue); !ok || b.BoolValue {
		t.Fatal("lost false")
	}
	if s, ok := values[2].Value.(*otlp.AnyValue_StringValue); !ok || s.StringValue != "" {
		t.Fatal("lost empty string")
	}
	typed := decoded.Values[2].Value.GetArrayValue().GetValues()
	if len(typed) != 5 || typed[0].GetIntValue() != 7 || typed[1].GetDoubleValue() != 2.5 ||
		typed[2].GetArrayValue().GetValues()[0].GetStringValue() != "a" ||
		typed[3].GetArrayValue().GetValues()[0].GetKvlistValue().GetValues()[0].GetValue().GetStringValue() != "v" ||
		typed[4].GetKvlistValue().GetValues()[0].GetValue().GetStringValue() != "n" {
		t.Fatalf("unexpected typed values: %v", typed)
	}
	for range 100 {
		again, ok := Marshal(map[string]any{"counter": fields["counter"], "nested": fields["nested"], "typed": fields["typed"]})
		if !ok || !bytes.Equal(encoded, again) {
			t.Fatal("retry payload changed")
		}
	}
}

func TestMarshalRejectsInvalidOrExcessiveFields(t *testing.T) {
	for _, x := range []map[string]any{
		nil, {}, {"": 1}, {"invalid": math.Inf(1)}, {"invalid": math.NaN()},
		{"invalid": json.Number("Inf")}, {"invalid": json.Number("NaN")}, {"invalid": json.Number("1e309")},
		{"invalid": "\xff"}, {"invalid": struct{}{}}, {"inner": map[string]any{"": "bad"}},
		{"inner": map[string]string{"": "bad"}},
	} {
		if _, ok := Marshal(x); ok {
			t.Fatalf("accepted invalid field %v", x)
		}
	}
	var item any = "leaf"
	for range 31 {
		item = []any{item}
	}
	if _, ok := Marshal(map[string]any{"root": item}); !ok {
		t.Fatal("rejected the depth limit")
	}
	if _, ok := Marshal(map[string]any{"root": []any{item}}); ok {
		t.Fatal("accepted a value beyond the depth limit")
	}
}
