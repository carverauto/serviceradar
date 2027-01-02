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
	"encoding/json"
	"strconv"
	"strings"

	"github.com/openconfig/gnmi/proto/gnmi"
)

type parsedCoverageUpdate struct {
	origin    string
	elems     []*gnmi.PathElem
	rawJSON   string
	decoded   bool
	val       any
	decodeErr bool
}

func (pu *parsedCoverageUpdate) value() (any, bool) {
	if !pu.decoded {
		pu.decoded = true
		if pu.rawJSON == "" {
			pu.decodeErr = true
			return nil, false
		}
		dec := json.NewDecoder(strings.NewReader(pu.rawJSON))
		dec.UseNumber()
		if err := dec.Decode(&pu.val); err != nil {
			pu.decodeErr = true
			return nil, false
		}
	}
	if pu.decodeErr {
		return nil, false
	}
	return pu.val, true
}

func checkGNMIScopeCoverage(updates []gnmiSnapshotUpdate, reqPaths []gnmiScopePath) ([]string, []string) {
	distinctOrigins := make(map[string]struct{}, len(reqPaths))
	for _, sp := range reqPaths {
		distinctOrigins[sp.Origin] = struct{}{}
	}
	parsedUpdates := make([]parsedCoverageUpdate, 0, len(updates))
	for _, u := range updates {
		var elems []*gnmi.PathElem
		if u.Prefix != "" && u.Prefix != "/" {
			if pp, err := parseGNMIPath(u.Origin, u.Prefix); err == nil {
				elems = append(elems, pp.GetElem()...)
			}
		}
		if u.Path != "" && u.Path != "/" {
			if up, err := parseGNMIPath(u.Origin, u.Path); err == nil {
				elems = append(elems, up.GetElem()...)
			}
		}
		parsedUpdates = append(parsedUpdates, parsedCoverageUpdate{
			origin:  u.Origin,
			elems:   elems,
			rawJSON: cmp.Or(u.ValJSONIETF, u.ValJSON),
		})
	}

	covered := make([]string, 0, len(reqPaths))
	uncovered := make([]string, 0)
	seen := make(map[string]struct{}, len(reqPaths))
	for _, sp := range reqPaths {
		rp, err := parseGNMIPath(sp.Origin, sp.Path)
		if err != nil {
			uncovered = append(uncovered, sp.Path)
			continue
		}
		matched := false
		for i := range parsedUpdates {
			pu := &parsedUpdates[i]
			originOK := pu.origin == sp.Origin || (pu.origin == "" && len(distinctOrigins) == 1)
			if originOK && gnmiUpdateCoversScope(pu, rp.GetElem()) {
				matched = true
				break
			}
		}
		rel := formatGNMIRelativePath(rp)
		if matched {
			if _, ok := seen[rel]; !ok {
				seen[rel] = struct{}{}
				covered = append(covered, rel)
			}
		} else {
			uncovered = append(uncovered, rel)
		}
	}
	return covered, uncovered
}

func gnmiUpdateCoversScope(pu *parsedCoverageUpdate, rpElems []*gnmi.PathElem) bool {
	if gnmiPathElemsPrefix(rpElems, pu.elems) {
		return true
	}
	if len(pu.elems) > len(rpElems) || !gnmiPathElemsPrefix(pu.elems, rpElems) {
		return false
	}
	node, ok := pu.value()
	if !ok || node == nil {
		return false
	}
	if len(pu.elems) == 0 {
		return gnmiJSONHasPath(node, rpElems)
	}
	uLast := pu.elems[len(pu.elems)-1]
	rAtU := rpElems[len(pu.elems)-1]
	if len(uLast.GetKey()) == 0 && len(rAtU.GetKey()) > 0 {
		item, found := gnmiJSONFindListElem(node, rAtU.GetKey())
		if !found {
			return false
		}
		node = item
	}
	return gnmiJSONHasPath(node, rpElems[len(pu.elems):])
}

func gnmiJSONHasPath(node any, elems []*gnmi.PathElem) bool {
	if len(elems) == 0 {
		return node != nil
	}
	obj, ok := node.(map[string]any)
	if !ok {
		return false
	}
	child, ok := gnmiJSONLookupField(obj, elems[0].GetName())
	if !ok || child == nil {
		return false
	}
	if len(elems[0].GetKey()) > 0 {
		item, found := gnmiJSONFindListElem(child, elems[0].GetKey())
		if !found {
			return false
		}
		child = item
	}
	return gnmiJSONHasPath(child, elems[1:])
}

func gnmiJSONLookupField(obj map[string]any, name string) (any, bool) {
	if v, ok := obj[name]; ok {
		return v, true
	}
	wantMod, local := splitYANGMod(name)
	if wantMod != "" {
		v, ok := obj[local]
		return v, ok
	}
	var matched any
	count := 0
	for k, v := range obj {
		if _, kl := splitYANGMod(k); kl == local {
			matched = v
			count++
		}
	}
	if count == 1 {
		return matched, true
	}
	return nil, false
}

func gnmiJSONFindListElem(node any, keys map[string]string) (any, bool) {
	arr, ok := node.([]any)
	if !ok {
		return nil, false
	}
	for _, el := range arr {
		obj, ok := el.(map[string]any)
		if !ok {
			continue
		}
		allMatch := true
		for k, want := range keys {
			v, found := gnmiJSONLookupField(obj, k)
			got, okStr := gnmiJSONKeyString(v)
			if !found || !okStr || !gnmiKeyValueMatches(k, got, want) {
				allMatch = false
				break
			}
		}
		if allMatch {
			return obj, true
		}
	}
	return nil, false
}

func gnmiJSONKeyString(v any) (string, bool) {
	switch tv := v.(type) {
	case string:
		return tv, true
	case json.Number:
		return tv.String(), true
	case bool:
		return strconv.FormatBool(tv), true
	default:
		return "", false
	}
}

func gnmiKeyValueMatches(keyName, got, want string) bool {
	if got == want {
		return true
	}
	_, localKey := splitYANGMod(keyName)
	switch localKey {
	case "identifier", "type", "protocol", "afi-safi-name", "address-family":
		gm, gl := splitYANGMod(got)
		wm, wl := splitYANGMod(want)
		return gl == wl && (gm == "" || wm == "" || gm == wm)
	default:
		return false
	}
}

func gnmiPathElemsPrefix(prefix, target []*gnmi.PathElem) bool {
	if len(target) < len(prefix) {
		return false
	}
	for i := range prefix {
		if !gnmiElemNameMatches(prefix[i].GetName(), target[i].GetName()) {
			return false
		}
		if len(prefix[i].GetKey()) > 0 && !gnmiKeysEqual(prefix[i].GetKey(), target[i].GetKey()) {
			return false
		}
	}
	return true
}

func gnmiElemNameMatches(a, b string) bool {
	if a == b {
		return true
	}
	am, al := splitYANGMod(a)
	bm, bl := splitYANGMod(b)
	return al == bl && (am == "" || bm == "" || am == bm)
}

func splitYANGMod(name string) (string, string) {
	if idx := strings.IndexByte(name, ':'); idx > 0 && idx < len(name)-1 && !strings.ContainsRune(name[idx+1:], ':') {
		return name[:idx], name[idx+1:]
	}
	return "", name
}

func gnmiKeysEqual(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, va := range a {
		if vb, ok := b[k]; !ok || va != vb {
			return false
		}
	}
	return true
}
