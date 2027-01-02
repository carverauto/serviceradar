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

package main

import (
	"cmp"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"

	"github.com/openconfig/gnmi/proto/gnmi"
)

const (
	maxDecimal64Precision = 18
	decimalBase           = 10
)

var (
	errEmptyGNMIResponse = errors.New("empty_gnmi_get_response")
	errInvalidGNMIUpdate = errors.New("invalid_gnmi_update")
)

func validateGNMIResponsePath(p *gnmi.Path) error {
	if p == nil {
		return nil
	}
	if hasUnsafeControlChars(p.GetOrigin()) {
		return fmt.Errorf("%w: control character in origin", errInvalidGNMIUpdate)
	}
	for _, el := range p.GetElem() {
		name := el.GetName()
		if name == "" || hasUnsafeControlChars(name) {
			return fmt.Errorf("%w: invalid path element %q", errInvalidGNMIUpdate, name)
		}
		for k, v := range el.GetKey() {
			if k == "" || hasUnsafeControlChars(k) || hasUnsafeControlChars(v) {
				return fmt.Errorf("%w: invalid path key %q", errInvalidGNMIUpdate, k)
			}
		}
	}
	return nil
}

func resolveNotificationUpdateOrigin(prefix, path *gnmi.Path) (string, error) {
	po := prefix.GetOrigin()
	uo := path.GetOrigin()
	if po != "" && uo != "" && po != uo {
		return "", fmt.Errorf("%w: conflicting prefix origin %q and update origin %q", errInvalidGNMIUpdate, po, uo)
	}
	return cmp.Or(uo, po), nil
}

func decodeGNMIGetUpdates(resp *gnmi.GetResponse, encoding string) ([]gnmiSnapshotUpdate, error) {
	updates := make([]gnmiSnapshotUpdate, 0)
	for _, n := range resp.GetNotification() {
		if err := validateGNMIResponsePath(n.GetPrefix()); err != nil {
			return nil, err
		}
		prefixPath := ""
		if n.GetPrefix() != nil && len(n.GetPrefix().GetElem()) > 0 {
			prefixPath = formatGNMIRelativePath(n.GetPrefix())
		}
		for _, u := range n.GetUpdate() {
			if err := validateGNMIResponsePath(u.GetPath()); err != nil {
				return nil, err
			}
			origin, err := resolveNotificationUpdateOrigin(n.GetPrefix(), u.GetPath())
			if err != nil {
				return nil, err
			}
			if u.GetVal() == nil {
				return nil, fmt.Errorf("%w: missing typed value at %s", errInvalidGNMIValue, formatGNMIPath(n.GetPrefix(), u.GetPath()))
			}
			relPath := formatGNMIRelativePath(u.GetPath())
			item := gnmiSnapshotUpdate{
				Origin: origin,
				Prefix: prefixPath,
				Path:   relPath,
			}
			switch v := u.GetVal().GetValue().(type) {
			case *gnmi.TypedValue_JsonIetfVal:
				if !json.Valid(v.JsonIetfVal) {
					return nil, fmt.Errorf("%w: invalid json_ietf at %s", errInvalidGNMIValue, formatGNMIPath(n.GetPrefix(), u.GetPath()))
				}
				item.ValJSONIETF = string(v.JsonIetfVal)
			case *gnmi.TypedValue_JsonVal:
				if !json.Valid(v.JsonVal) {
					return nil, fmt.Errorf("%w: invalid json at %s", errInvalidGNMIValue, formatGNMIPath(n.GetPrefix(), u.GetPath()))
				}
				item.ValJSON = string(v.JsonVal)
			default:
				raw, err := typedValueToJSONRaw(u.GetVal(), formatGNMIPath(n.GetPrefix(), u.GetPath()))
				if err != nil {
					return nil, err
				}
				if encoding == gnmiEncodingJSON {
					item.ValJSON = string(raw)
				} else {
					item.ValJSONIETF = string(raw)
				}
			}
			updates = append(updates, item)
		}
	}
	if len(updates) == 0 {
		return nil, errEmptyGNMIResponse
	}
	return updates, nil
}

func extractGNMIGetBody(resp *gnmi.GetResponse, encoding, dataType string, reqPaths []gnmiScopePath) (string, error) {
	if encoding == gnmiEncodingASCII {
		var parts []string
		for _, n := range resp.GetNotification() {
			if err := validateGNMIResponsePath(n.GetPrefix()); err != nil {
				return "", err
			}
			for _, u := range n.GetUpdate() {
				if err := validateGNMIResponsePath(u.GetPath()); err != nil {
					return "", err
				}
				if _, err := resolveNotificationUpdateOrigin(n.GetPrefix(), u.GetPath()); err != nil {
					return "", err
				}
				if u.GetVal() == nil {
					return "", fmt.Errorf("%w: missing ascii typed value at %s", errInvalidGNMIValue, formatGNMIPath(n.GetPrefix(), u.GetPath()))
				}
				switch v := u.GetVal().GetValue().(type) {
				case *gnmi.TypedValue_AsciiVal:
					parts = append(parts, v.AsciiVal)
				case *gnmi.TypedValue_StringVal:
					parts = append(parts, v.StringVal)
				default:
					return "", fmt.Errorf(
						"%w: unsupported ascii typed value %T at %s",
						errInvalidGNMIValue,
						u.GetVal().GetValue(),
						formatGNMIPath(n.GetPrefix(), u.GetPath()),
					)
				}
			}
		}
		if len(parts) == 0 {
			return "", errEmptyGNMIResponse
		}
		return strings.Join(parts, "\n"), nil
	}

	updates, err := decodeGNMIGetUpdates(resp, encoding)
	if err != nil {
		return "", err
	}

	reqCopy := make([]gnmiScopePath, len(reqPaths))
	copy(reqCopy, reqPaths)
	slices.SortFunc(reqCopy, func(a, b gnmiScopePath) int {
		if d := cmp.Compare(a.Origin, b.Origin); d != 0 {
			return d
		}
		return cmp.Compare(a.Path, b.Path)
	})

	env := gnmiConfigSnapshotEnvelope{
		Schema:         gnmiSnapshotEnvelopeSchema,
		DataType:       strings.ToUpper(strings.TrimSpace(dataType)),
		Encoding:       strings.ToUpper(strings.TrimSpace(encoding)),
		RequestedPaths: reqCopy,
		Updates:        updates,
	}
	b, err := json.Marshal(env)
	return string(b), err
}

func typedValueToJSONRaw(tv *gnmi.TypedValue, pathKey string) (json.RawMessage, error) {
	if tv == nil {
		return json.RawMessage("null"), nil
	}
	switch v := tv.GetValue().(type) {
	case *gnmi.TypedValue_JsonIetfVal:
		if !json.Valid(v.JsonIetfVal) {
			return nil, fmt.Errorf("%w: invalid json_ietf at %s", errInvalidGNMIValue, pathKey)
		}
		return json.RawMessage(v.JsonIetfVal), nil
	case *gnmi.TypedValue_JsonVal:
		if !json.Valid(v.JsonVal) {
			return nil, fmt.Errorf("%w: invalid json at %s", errInvalidGNMIValue, pathKey)
		}
		return json.RawMessage(v.JsonVal), nil
	case *gnmi.TypedValue_StringVal:
		b, err := json.Marshal(v.StringVal)
		return json.RawMessage(b), err
	case *gnmi.TypedValue_AsciiVal:
		b, err := json.Marshal(v.AsciiVal)
		return json.RawMessage(b), err
	case *gnmi.TypedValue_IntVal:
		b, err := json.Marshal(v.IntVal)
		return json.RawMessage(b), err
	case *gnmi.TypedValue_UintVal:
		b, err := json.Marshal(v.UintVal)
		return json.RawMessage(b), err
	case *gnmi.TypedValue_BoolVal:
		b, err := json.Marshal(v.BoolVal)
		return json.RawMessage(b), err
	case *gnmi.TypedValue_FloatVal:
		//nolint:staticcheck // gNMI devices still emit wire FloatVal.
		return marshalFiniteFloat(float64(v.FloatVal), "float", pathKey)
	case *gnmi.TypedValue_DoubleVal:
		return marshalFiniteFloat(v.DoubleVal, "double", pathKey)
	case *gnmi.TypedValue_DecimalVal:
		//nolint:staticcheck // gNMI devices still emit wire DecimalVal.
		if v.DecimalVal == nil {
			return json.RawMessage("null"), nil
		}
		//nolint:staticcheck // gNMI devices still emit wire DecimalVal.
		return formatDecimal64(v.DecimalVal.GetDigits(), v.DecimalVal.GetPrecision(), pathKey)
	case *gnmi.TypedValue_BytesVal:
		b, err := json.Marshal(base64.StdEncoding.EncodeToString(v.BytesVal))
		return json.RawMessage(b), err
	case *gnmi.TypedValue_LeaflistVal:
		elems := v.LeaflistVal.GetElement()
		items := make([]json.RawMessage, 0, len(elems))
		for _, el := range elems {
			raw, err := typedValueToJSONRaw(el, pathKey)
			if err != nil {
				return nil, err
			}
			items = append(items, raw)
		}
		b, err := json.Marshal(items)
		return json.RawMessage(b), err
	default:
		return nil, fmt.Errorf("%w: unsupported typed value %T at %s", errInvalidGNMIValue, tv.GetValue(), pathKey)
	}
}

func marshalFiniteFloat(val float64, kind, pathKey string) (json.RawMessage, error) {
	if math.IsNaN(val) || math.IsInf(val, 0) {
		return nil, fmt.Errorf("%w: non-finite %s at %s", errInvalidGNMIValue, kind, pathKey)
	}
	b, err := json.Marshal(val)
	return json.RawMessage(b), err
}

func formatDecimal64(digits int64, precision uint32, pathKey string) (json.RawMessage, error) {
	if precision > maxDecimal64Precision {
		return nil, fmt.Errorf(
			"%w: decimal64 precision %d out of range at %s",
			errInvalidGNMIValue, precision, pathKey,
		)
	}
	if precision == 0 || digits == 0 {
		return json.RawMessage(strconv.FormatInt(digits, decimalBase)), nil
	}
	neg := digits < 0
	var mag uint64
	if neg {
		mag = uint64(-(digits + 1)) + 1
	} else {
		mag = uint64(digits)
	}
	raw := strconv.FormatUint(mag, decimalBase)
	p := int(precision)
	var intPart, fracPart string
	if len(raw) <= p {
		intPart = "0"
		fracPart = strings.Repeat("0", p-len(raw)) + raw
	} else {
		intPart = raw[:len(raw)-p]
		fracPart = raw[len(raw)-p:]
	}
	fracPart = strings.TrimRight(fracPart, "0")
	var b strings.Builder
	if neg {
		b.WriteByte('-')
	}
	b.WriteString(intPart)
	if fracPart != "" {
		b.WriteByte('.')
		b.WriteString(fracPart)
	}
	return json.RawMessage(b.String()), nil
}
