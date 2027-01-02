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
	"bytes"
	"cmp"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/openconfig/gnmi/proto/gnmi"
)

const (
	gnmiEncodingASCII = "ascii"
	gnmiEncodingJSON  = "json"
)

func hasUnsafeControlChars(s string) bool {
	return strings.ContainsAny(s, "\x00\r\n")
}

func configFormatForEncoding(enc string) string {
	switch strings.ToLower(strings.TrimSpace(enc)) {
	case gnmiEncodingJSON:
		return "yang_json"
	case gnmiEncodingASCII:
		return "cli_text"
	default:
		return "yang_json_ietf"
	}
}

func parseGNMIEncoding(raw string) (gnmi.Encoding, string, error) {
	norm := strings.ToLower(strings.TrimSpace(raw))
	if norm == "" {
		norm = defaultGNMIEncoding
	}
	switch norm {
	case "json_ietf":
		return gnmi.Encoding_JSON_IETF, norm, nil
	case gnmiEncodingJSON:
		return gnmi.Encoding_JSON, norm, nil
	case gnmiEncodingASCII:
		return gnmi.Encoding_ASCII, norm, nil
	}
	return 0, "", fmt.Errorf("%w: %s", errInvalidGNMIEnc, raw)
}

func parseGNMIDataType(raw string) (gnmi.GetRequest_DataType, string, error) {
	norm := strings.ToUpper(strings.TrimSpace(raw))
	if norm == "" {
		norm = defaultGNMIDataType
	}
	switch norm {
	case "CONFIG":
		return gnmi.GetRequest_CONFIG, norm, nil
	case "STATE":
		return gnmi.GetRequest_STATE, norm, nil
	case "OPERATIONAL":
		return gnmi.GetRequest_OPERATIONAL, norm, nil
	case "ALL":
		return gnmi.GetRequest_ALL, norm, nil
	}
	return 0, "", fmt.Errorf("%w: %s", errInvalidGNMIType, raw)
}

func parseGNMIPath(origin, raw string) (*gnmi.Path, error) {
	if hasUnsafeControlChars(origin) || hasUnsafeControlChars(raw) {
		return nil, fmt.Errorf("%w: control character rejected", errInvalidGNMIPath)
	}
	if !strings.HasPrefix(raw, "/") {
		return nil, fmt.Errorf("%w: path %q must start with '/'", errInvalidGNMIPath, raw)
	}
	if raw == "/" {
		return &gnmi.Path{Origin: origin}, nil
	}
	if strings.HasSuffix(raw, "/") {
		return nil, fmt.Errorf("%w: trailing slash in %q", errInvalidGNMIPath, raw)
	}
	p := raw[1:]
	elems := make([]*gnmi.PathElem, 0, strings.Count(p, "/")+1)
	for i := 0; i < len(p); {
		start := i
		for i < len(p) && p[i] != '/' && p[i] != '[' && p[i] != ']' {
			i++
		}
		name := p[start:i]
		if name == "" || (i < len(p) && p[i] == ']') {
			return nil, fmt.Errorf("%w: bad element in %q", errInvalidGNMIPath, raw)
		}
		var keys map[string]string
		for i < len(p) && p[i] == '[' {
			k, v, next, err := parseGNMIPathSelector(p, i+1, raw)
			if err != nil {
				return nil, err
			}
			if keys == nil {
				keys = make(map[string]string, 2)
			}
			if _, dup := keys[k]; dup {
				return nil, fmt.Errorf("%w: duplicate key %q in %q", errInvalidGNMIPath, k, raw)
			}
			keys[k], i = v, next
		}
		elems = append(elems, &gnmi.PathElem{Name: name, Key: keys})
		if i < len(p) {
			if p[i] != '/' || i+1 == len(p) {
				return nil, fmt.Errorf("%w: invalid separator in %q", errInvalidGNMIPath, raw)
			}
			i++
		}
	}
	return &gnmi.Path{Origin: origin, Elem: elems}, nil
}

func parseGNMIPathSelector(p string, start int, raw string) (string, string, int, error) {
	i := start
	for i < len(p) && p[i] != '=' && p[i] != ']' {
		i++
	}
	if i >= len(p) || p[i] != '=' || i == start {
		return "", "", 0, fmt.Errorf("%w: invalid selector in %q", errInvalidGNMIPath, raw)
	}
	key := p[start:i]
	var val strings.Builder
	for i++; i < len(p); i++ {
		if p[i] == '\\' {
			if i+1 >= len(p) {
				return "", "", 0, fmt.Errorf("%w: trailing escape in %q", errInvalidGNMIPath, raw)
			}
			i++
			val.WriteByte(p[i])
			continue
		}
		if p[i] == ']' {
			return key, val.String(), i + 1, nil
		}
		val.WriteByte(p[i])
	}
	return "", "", 0, fmt.Errorf("%w: unclosed '[' in %q", errInvalidGNMIPath, raw)
}

func escapeGNMIKeyValue(v string) string {
	var b strings.Builder
	b.Grow(len(v))
	for i := 0; i < len(v); i++ {
		switch v[i] {
		case '\\', ']', '[', '/', '=':
			b.WriteByte('\\')
		}
		b.WriteByte(v[i])
	}
	return b.String()
}

const gnmiSnapshotEnvelopeSchema = "serviceradar.gnmi_config_snapshot.v1"

type gnmiScopePathInput struct {
	Origin *string `json:"origin,omitempty"`
	Path   string  `json:"path"`
}

type gnmiScopePath struct {
	Origin string `json:"origin"`
	Path   string `json:"path"`
}

func resolveOrigin(explicit *string, fallback string) string {
	if explicit != nil {
		return *explicit
	}
	return fallback
}

type gnmiSnapshotUpdate struct {
	Origin      string `json:"origin"`
	Prefix      string `json:"prefix"`
	Path        string `json:"path"`
	ValJSONIETF string `json:"val_json_ietf,omitempty"`
	ValJSON     string `json:"val_json,omitempty"`
}

type gnmiConfigSnapshotEnvelope struct {
	Schema         string               `json:"schema"`
	DataType       string               `json:"data_type"`
	Encoding       string               `json:"encoding"`
	RequestedPaths []gnmiScopePath      `json:"requested_paths"`
	Updates        []gnmiSnapshotUpdate `json:"updates"`
}

func formatGNMIRelativePath(p *gnmi.Path) string {
	if p == nil || len(p.GetElem()) == 0 {
		return "/"
	}
	var b strings.Builder
	for _, el := range p.GetElem() {
		b.WriteByte('/')
		b.WriteString(el.GetName())
		if len(el.GetKey()) == 0 {
			continue
		}
		keys := make([]string, 0, len(el.GetKey()))
		for k := range el.GetKey() {
			keys = append(keys, k)
		}
		slices.Sort(keys)
		for _, k := range keys {
			b.WriteByte('[')
			b.WriteString(k)
			b.WriteByte('=')
			b.WriteString(escapeGNMIKeyValue(el.GetKey()[k]))
			b.WriteByte(']')
		}
	}
	return b.String()
}

func formatGNMIPath(prefix, rel *gnmi.Path) string {
	origin := cmp.Or(rel.GetOrigin(), prefix.GetOrigin())
	var b strings.Builder
	if origin != "" {
		b.WriteString(origin)
		b.WriteByte(':')
	}
	for _, elems := range [][]*gnmi.PathElem{prefix.GetElem(), rel.GetElem()} {
		for _, el := range elems {
			b.WriteByte('/')
			b.WriteString(el.GetName())
			if len(el.GetKey()) == 0 {
				continue
			}
			keys := make([]string, 0, len(el.GetKey()))
			for k := range el.GetKey() {
				keys = append(keys, k)
			}
			slices.Sort(keys)
			for _, k := range keys {
				b.WriteByte('[')
				b.WriteString(k)
				b.WriteByte('=')
				b.WriteString(escapeGNMIKeyValue(el.GetKey()[k]))
				b.WriteByte(']')
			}
		}
	}
	if b.Len() == 0 || (origin != "" && b.Len() == len(origin)+1) {
		b.WriteByte('/')
	}
	return b.String()
}

func encodeGNMITypedValue(enc string, raw json.RawMessage) (*gnmi.TypedValue, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, fmt.Errorf("%w: empty value", errInvalidGNMIValue)
	}
	if enc != "json_ietf" {
		return nil, fmt.Errorf("%w: %s", errInvalidGNMIEnc, enc)
	}
	if !json.Valid(trimmed) {
		return nil, fmt.Errorf("%w: invalid %s payload", errInvalidGNMIValue, enc)
	}
	return &gnmi.TypedValue{Value: &gnmi.TypedValue_JsonIetfVal{JsonIetfVal: bytes.Clone(trimmed)}}, nil
}
