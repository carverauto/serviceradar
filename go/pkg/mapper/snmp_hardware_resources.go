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

package mapper

import (
	"maps"
	"math"
	"slices"
	"strconv"
	"strings"
)

// ParseHostResourcesCPU parses HOST-RESOURCES-MIB hrProcessorLoad walk entries.
func ParseHostResourcesCPU(entries []SNMPWalkEntry) []HardwareResourceSample {
	var out []HardwareResourceSample
	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		idx, ok := cutOIDPrefix(oid, OIDHrProcessorLoad)
		if !ok {
			continue
		}
		val, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64)
		if err != nil {
			continue
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "cpu_core_" + idx,
			Name:           "CPU Core " + idx,
			Category:       "cpu",
			Used:           val,
			HasUsed:        true,
			Limit:          100,
			HasLimit:       true,
			UtilizationPct: val,
			HasUtilization: true,
			Unit:           "%",
		})
	}
	return out
}

// ParseHostResourcesMemory parses HOST-RESOURCES-MIB hrStorageTable entries for
// RAM, buffers, cached, and swap memory pools into HardwareResourceSample values.
func ParseHostResourcesMemory(entries []SNMPWalkEntry) []HardwareResourceSample {
	type storageRow struct {
		descr string
		units float64
		size  float64
		used  float64
		hasU  bool
		hasS  bool
		hasUs bool
	}

	byIdx := make(map[string]*storageRow)
	ensure := func(idx string) *storageRow {
		r, ok := byIdx[idx]
		if !ok {
			r = &storageRow{units: 1}
			byIdx[idx] = r
		}
		return r
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		rest, ok := cutOIDPrefix(oid, oidHrStorageTable)
		if !ok {
			continue
		}
		col, idx, found := strings.Cut(rest, ".")
		if !found || idx == "" {
			continue
		}
		switch col {
		case "3":
			ensure(idx).descr = strings.TrimSpace(e.Value)
		case "4":
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil && v > 0 {
				r := ensure(idx)
				r.units, r.hasU = v, true
			}
		case "5":
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensure(idx)
				r.size, r.hasS = v, true
			}
		case "6":
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				r := ensure(idx)
				r.used, r.hasUs = v, true
			}
		}
	}

	keys := slices.Sorted(maps.Keys(byIdx))
	var out []HardwareResourceSample
	for _, k := range keys {
		r := byIdx[k]
		lower := strings.ToLower(r.descr)
		if !strings.Contains(lower, "memory") && !strings.Contains(lower, "ram") &&
			!strings.Contains(lower, "swap") && !strings.Contains(lower, "buffer") &&
			!strings.Contains(lower, "cache") {
			continue
		}
		limitBytes := r.size * r.units
		usedBytes := r.used * r.units
		hasLimit := r.hasS && limitBytes > 0
		hasUtil := r.hasUs && hasLimit
		var pct float64
		if hasUtil {
			pct = math.Round((usedBytes/limitBytes)*10000) / 100
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "hr_memory_" + k,
			Name:           r.descr,
			Category:       "memory",
			Used:           usedBytes,
			HasUsed:        r.hasUs,
			Limit:          limitBytes,
			HasLimit:       hasLimit,
			UtilizationPct: pct,
			HasUtilization: hasUtil,
			Unit:           "By",
		})
	}
	return out
}

type ciscoMemRow struct {
	name    string
	used    float64
	free    float64
	hasUsed bool
	hasFree bool
}

type jnxModRow struct {
	descr  string
	cpu    float64
	buf    float64
	hasCPU bool
	hasBuf bool
}

// ParseVendorModuleResources parses per-module CPU and memory resources from
// CISCO-MEMORY-POOL-MIB, CISCO-PROCESS-MIB, and JUNIPER-MIB jnxOperatingTable.
func ParseVendorModuleResources(entries []SNMPWalkEntry) []HardwareResourceSample {
	ciscoMems := make(map[string]*ciscoMemRow)
	ciscoCPUs := make(map[string]float64)
	jnxMods := make(map[string]*jnxModRow)

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		applyVendorModuleEntry(oid, e.Value, ciscoMems, ciscoCPUs, jnxMods)
	}

	return collectVendorModuleSamples(ciscoMems, ciscoCPUs, jnxMods)
}

func ensureCiscoMemRow(ciscoMems map[string]*ciscoMemRow, idx string) *ciscoMemRow {
	r, exists := ciscoMems[idx]
	if !exists {
		r = &ciscoMemRow{}
		ciscoMems[idx] = r
	}
	return r
}

func ensureJnxModRow(jnxMods map[string]*jnxModRow, idx string) *jnxModRow {
	r, exists := jnxMods[idx]
	if !exists {
		r = &jnxModRow{}
		jnxMods[idx] = r
	}
	return r
}

func applyVendorModuleEntry(
	oid, value string,
	ciscoMems map[string]*ciscoMemRow,
	ciscoCPUs map[string]float64,
	jnxMods map[string]*jnxModRow,
) {
	if rest, ok := cutOIDPrefix(oid, oidCiscoMemoryPoolTable); ok {
		col, idx, found := strings.Cut(rest, ".")
		if !found || idx == "" {
			return
		}
		switch col {
		case "2":
			ensureCiscoMemRow(ciscoMems, idx).name = strings.TrimSpace(value)
		case "5":
			if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
				r := ensureCiscoMemRow(ciscoMems, idx)
				r.used, r.hasUsed = v, true
			}
		case "6":
			if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
				r := ensureCiscoMemRow(ciscoMems, idx)
				r.free, r.hasFree = v, true
			}
		}
		return
	}
	if rest, ok := cutOIDPrefix(oid, oidCiscoCPUTotalTable); ok {
		col, idx, found := strings.Cut(rest, ".")
		if !found || idx == "" {
			return
		}
		if col == "8" {
			if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
				ciscoCPUs[idx] = v
			}
		} else if col == "5" {
			if _, exists := ciscoCPUs[idx]; !exists {
				if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
					ciscoCPUs[idx] = v
				}
			}
		}
		return
	}
	if rest, ok := cutOIDPrefix(oid, oidJnxOperatingTable); ok {
		col, idx, found := strings.Cut(rest, ".")
		if !found || idx == "" {
			return
		}
		switch col {
		case "5":
			ensureJnxModRow(jnxMods, idx).descr = strings.TrimSpace(value)
		case "8":
			if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
				r := ensureJnxModRow(jnxMods, idx)
				r.cpu, r.hasCPU = v, true
			}
		case "11":
			if v, err := strconv.ParseFloat(strings.TrimSpace(value), 64); err == nil {
				r := ensureJnxModRow(jnxMods, idx)
				r.buf, r.hasBuf = v, true
			}
		}
	}
}

func collectVendorModuleSamples(
	ciscoMems map[string]*ciscoMemRow,
	ciscoCPUs map[string]float64,
	jnxMods map[string]*jnxModRow,
) []HardwareResourceSample {
	var out []HardwareResourceSample
	for _, k := range slices.Sorted(maps.Keys(ciscoMems)) {
		r := ciscoMems[k]
		total := r.used + r.free
		hasLimit := r.hasUsed && r.hasFree && total > 0
		var pct float64
		if hasLimit {
			pct = math.Round((r.used/total)*10000) / 100
		}
		name := r.name
		if name == "" {
			name = "Memory Pool " + k
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "cisco_mem_" + k,
			Name:           name,
			Category:       "memory",
			Used:           r.used,
			HasUsed:        r.hasUsed,
			Limit:          total,
			HasLimit:       hasLimit,
			UtilizationPct: pct,
			HasUtilization: hasLimit,
			Unit:           "By",
		})
	}
	for _, k := range slices.Sorted(maps.Keys(ciscoCPUs)) {
		v := ciscoCPUs[k]
		out = append(out, HardwareResourceSample{
			ResourceKey:    "cisco_cpu_" + k,
			Name:           "CPU Module " + k,
			Category:       "cpu",
			Used:           v,
			HasUsed:        true,
			Limit:          100,
			HasLimit:       true,
			UtilizationPct: v,
			HasUtilization: true,
			Unit:           "%",
		})
	}
	for _, k := range slices.Sorted(maps.Keys(jnxMods)) {
		r := jnxMods[k]
		label := r.descr
		if label == "" {
			label = "Module " + k
		}
		if r.hasCPU {
			out = append(out, HardwareResourceSample{
				ResourceKey:    "jnx_cpu_" + k,
				Name:           label + " CPU",
				Category:       "cpu",
				Used:           r.cpu,
				HasUsed:        true,
				Limit:          100,
				HasLimit:       true,
				UtilizationPct: r.cpu,
				HasUtilization: true,
				Unit:           "%",
			})
		}
		if r.hasBuf {
			out = append(out, HardwareResourceSample{
				ResourceKey:    "jnx_mem_" + k,
				Name:           label + " Memory",
				Category:       "memory",
				Used:           r.buf,
				HasUsed:        true,
				Limit:          100,
				HasLimit:       true,
				UtilizationPct: r.buf,
				HasUtilization: true,
				Unit:           "%",
			})
		}
	}
	return out
}

// ParseAristaHardwareUtilTable parses ARISTA-HARDWARE-UTILIZATION-MIB entries.
func ParseAristaHardwareUtilTable(entries []SNMPWalkEntry) []HardwareResourceSample {
	type aristaRow struct {
		resource          string
		feature           string
		forwardingElement string
		inUse             float64
		free              float64
		maxEntries        float64
		hasInUse          bool
		hasFree           bool
		hasMax            bool
	}

	byKey := make(map[string]*aristaRow)
	ensure := func(idx string) *aristaRow {
		r, ok := byKey[idx]
		if !ok {
			r = &aristaRow{}
			byKey[idx] = r
		}
		return r
	}

	for _, e := range entries {
		oid := strings.TrimPrefix(strings.TrimSpace(e.OID), ".")
		rest, ok := cutOIDPrefix(oid, oidAristaHWUtilTable)
		if !ok {
			continue
		}
		col, idx, found := strings.Cut(rest, ".")
		if !found || idx == "" {
			continue
		}
		switch col {
		case "1":
			ensure(idx).resource = strings.TrimSpace(e.Value)
		case "2":
			ensure(idx).feature = strings.TrimSpace(e.Value)
		case "3":
			ensure(idx).forwardingElement = strings.TrimSpace(e.Value)
		case "4":
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				row := ensure(idx)
				row.inUse, row.hasInUse = v, true
			}
		case "5":
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				row := ensure(idx)
				row.free, row.hasFree = v, true
			}
		case "7":
			if v, err := strconv.ParseFloat(strings.TrimSpace(e.Value), 64); err == nil {
				row := ensure(idx)
				row.maxEntries, row.hasMax = v, true
			}
		}
	}

	keys := slices.Sorted(maps.Keys(byKey))
	out := make([]HardwareResourceSample, 0, len(keys))
	for _, k := range keys {
		r := byKey[k]
		parts := make([]string, 0, 3)
		for _, p := range []string{r.resource, r.feature, r.forwardingElement} {
			if p != "" {
				parts = append(parts, p)
			}
		}
		name := strings.Join(parts, " / ")
		if name == "" {
			name = "arista_hw_" + k
		}
		var limit float64
		var hasLimit bool
		switch {
		case r.hasMax && r.maxEntries > 0:
			limit, hasLimit = r.maxEntries, true
		case r.hasInUse && r.hasFree && (r.inUse+r.free) > 0:
			limit, hasLimit = r.inUse+r.free, true
		}
		var pct float64
		hasUtil := r.hasInUse && hasLimit && limit > 0
		if hasUtil {
			pct = math.Round((r.inUse/limit)*10000) / 100
		}
		out = append(out, HardwareResourceSample{
			ResourceKey:    "arista_hw_" + k,
			Name:           name,
			Category:       "tcam",
			Used:           r.inUse,
			HasUsed:        r.hasInUse,
			Limit:          limit,
			HasLimit:       hasLimit,
			UtilizationPct: pct,
			HasUtilization: hasUtil,
			Unit:           "entries",
		})
	}
	return out
}
