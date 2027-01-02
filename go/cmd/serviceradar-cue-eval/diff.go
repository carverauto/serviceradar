package main

import (
	"fmt"
	"reflect"
	"sort"
	"strings"
)

func computeSemanticDiff(observed, desired map[string]any) ([]string, []map[string]any) {
	paths := []string{}
	ops := []map[string]any{}
	diffValue("", observed, desired, &paths, &ops)
	return paths, ops
}

func appendDiff(paths *[]string, ops *[]map[string]any, p, op string, from, to any) {
	*paths = append(*paths, p)
	*ops = append(*ops, map[string]any{"path": p, "op": op, "from": from, "to": to})
}

func isOrderedSlicePath(prefix string) bool {
	return strings.HasSuffix(prefix, ".rules") || strings.HasSuffix(prefix, ".entries")
}

func sliceIdentityKey(prefix string, obs, des []any) (string, bool) {
	if isOrderedSlicePath(prefix) || (len(obs) == 0 && len(des) == 0) {
		return "", false
	}
	for _, candidate := range []string{"name", "username", "host"} {
		if allUniqueStringField(obs, candidate) && allUniqueStringField(des, candidate) {
			return candidate, true
		}
	}
	return "", false
}

func allUniqueStringField(items []any, field string) bool {
	seen := make(map[string]struct{}, len(items))
	for _, item := range items {
		m, ok := item.(map[string]any)
		if !ok {
			return false
		}
		v, ok := m[field].(string)
		if !ok || v == "" {
			return false
		}
		if _, dup := seen[v]; dup {
			return false
		}
		seen[v] = struct{}{}
	}
	return true
}

func diffValue(prefix string, obs, des any, paths *[]string, ops *[]map[string]any) {
	if reflect.DeepEqual(obs, des) {
		return
	}
	obsMap, obsIsMap := obs.(map[string]any)
	desMap, desIsMap := des.(map[string]any)
	if obsIsMap && desIsMap {
		keys := make([]string, 0, len(desMap))
		for k := range desMap {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			childPath := k
			if prefix != "" {
				childPath = prefix + "." + k
			}
			ov, hasObs := obsMap[k]
			dv := desMap[k]
			if !hasObs {
				appendDiff(paths, ops, childPath, "add", nil, dv)
			} else {
				diffValue(childPath, ov, dv, paths, ops)
			}
		}
		return
	}

	obsSlice, obsIsSlice := obs.([]any)
	desSlice, desIsSlice := des.([]any)
	if obsIsSlice && desIsSlice {
		if idKey, ok := sliceIdentityKey(prefix, obsSlice, desSlice); ok {
			obsByID := make(map[string]map[string]any, len(obsSlice))
			for _, item := range obsSlice {
				m := item.(map[string]any)
				obsByID[m[idKey].(string)] = m
			}
			for _, item := range desSlice {
				m := item.(map[string]any)
				idVal := m[idKey].(string)
				elemPath := fmt.Sprintf("%s[%s]", prefix, idVal)
				if obsItem, exists := obsByID[idVal]; exists {
					diffValue(elemPath, obsItem, m, paths, ops)
				} else {
					appendDiff(paths, ops, elemPath, "add", nil, m)
				}
			}
			return
		}
		minLen := min(len(obsSlice), len(desSlice))
		for i := 0; i < minLen; i++ {
			diffValue(fmt.Sprintf("%s[%d]", prefix, i), obsSlice[i], desSlice[i], paths, ops)
		}
		for i := minLen; i < len(desSlice); i++ {
			appendDiff(paths, ops, fmt.Sprintf("%s[%d]", prefix, i), "add", nil, desSlice[i])
		}
		for i := minLen; i < len(obsSlice); i++ {
			appendDiff(paths, ops, fmt.Sprintf("%s[%d]", prefix, i), "remove", obsSlice[i], nil)
		}
		return
	}
	appendDiff(paths, ops, prefix, "replace", obs, des)
}
