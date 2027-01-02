package main

import "strings"

// naDeviceMeta captures the OpenText NA metadata fields used to derive a
// canonical ServiceRadar vendor_syntax identifier.
type naDeviceMeta struct {
	Driver string
	Vendor string
	Model  string
	OS     string
}

// mapVendorSyntax maps OpenText NA device metadata (driverName/driver, vendor,
// model, os/softwareVersion) to a canonical ServiceRadar vendor_syntax value.
// Returns "" when unrecognized so Core falls back cleanly to inventory metadata
// or downparser auto-detection.
func mapVendorSyntax(meta naDeviceMeta) string {
	if syntax := matchDriverSyntax(meta.Driver); syntax != "" {
		return syntax
	}

	combined := strings.ToLower(strings.TrimSpace(strings.Join([]string{
		meta.Vendor,
		meta.OS,
		meta.Model,
	}, " ")))
	if combined == "" {
		return ""
	}

	return matchCombinedSyntax(combined)
}

func matchDriverSyntax(raw string) string {
	s := normalizeSyntaxToken(raw)
	if s == "" {
		return ""
	}
	return matchNormalizedSyntax(s)
}

func matchCombinedSyntax(combined string) string {
	s := normalizeSyntaxToken(combined)
	if s == "" {
		return ""
	}
	return matchNormalizedSyntax(s)
}

func normalizeSyntaxToken(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.NewReplacer("_", " ", "-", " ", "/", " ", ".", " ").Replace(s)
	return strings.Join(strings.Fields(s), " ")
}

func matchNormalizedSyntax(s string) string {
	switch {
	// Order matters: match more specific OS variants before generic families.
	case containsAny(s, "ios xr", "iosxr", "asr 9", "asr9", "ncs 5", "ncs5", "crs"):
		return "cisco_iosxr"
	case containsAny(s, "ios xe", "iosxe"):
		return "cisco_iosxe"
	case containsAny(s, "nx os", "nxos", "nexus"):
		return "cisco_nxos"
	case containsAny(s, "cisco ios", "catalyst", "c2960", "c3560", "c3750", "c3850", "c9200", "c9300", "isr4", "isr 4"):
		return "cisco_ios"
	case strings.Contains(s, "arista") || containsWord(s, "eos"):
		return "arista_eos"
	case containsAny(s, "juniper", "junos"):
		return "juniper_junos"
	case containsAny(s, "palo alto", "paloalto", "pan os", "panos"):
		return "paloalto_panos"
	case containsAny(s, "fortinet", "fortios", "fortigate"):
		return "fortinet_fortios"
	case containsAny(s, "mikrotik", "routeros"):
		return "mikrotik_routeros"
	case containsAny(s, "aos cx", "aoscx", "arubacx", "aruba cx"):
		return "aruba_aos_cx"
	case containsAny(s, "procurve", "arubaos switch", "aruba os switch", "hp switch", "hp procurve", "hewlett packard procurve"):
		return "hp_procurve"
	case containsAny(s, "nokia", "alcatel", "sr os", "sros", "timos"):
		return "nokia_sros"
	case containsAny(s, "f5", "big ip", "bigip", "tmos"):
		return "f5_bigip"
	case containsAny(s, "vyos"):
		return "vyos"
	default:
		return ""
	}
}

func containsAny(s string, needles ...string) bool {
	for _, needle := range needles {
		if strings.Contains(s, needle) {
			return true
		}
	}
	return false
}

func containsWord(s, word string) bool {
	for _, field := range strings.Fields(s) {
		if field == word {
			return true
		}
	}
	return false
}

// deviceMetaFromItem extracts OpenText NA vendor/driver/model/OS fields from a
// target item delivered via target_items (checking top-level, fields, metadata,
// and metadata.source_metadata).
func deviceMetaFromItem(item map[string]any) naDeviceMeta {
	return naDeviceMeta{
		Driver: firstItemString(item,
			"driver_name", "driverName", "driver",
			"metadata.source_metadata.driver_name",
			"metadata.driver_name", "metadata.os_name",
		),
		Vendor: firstItemString(item,
			"vendor", "vendor_name", "vendorName",
			"metadata.vendor", "metadata.vendor_name",
		),
		Model: firstItemString(item,
			"model", "device_model", "deviceModel",
			"metadata.model", "metadata.hw_info.model",
		),
		OS: firstItemString(item,
			"os", "software_version", "softwareVersion",
			"metadata.source_metadata.software_version",
			"metadata.os_version", "metadata.os.name",
		),
	}
}

func firstItemString(item map[string]any, paths ...string) string {
	for _, path := range paths {
		if value := lookupNestedField(item, path); value != nil {
			if text := strings.TrimSpace(checkItemString(value)); text != "" {
				return text
			}
		}
	}
	return ""
}

func lookupNestedField(item map[string]any, path string) any {
	if item == nil {
		return nil
	}
	if fields, ok := item["fields"].(map[string]any); ok {
		if value, exists := fields[path]; exists && value != nil {
			return value
		}
		if value := walkNestedMap(fields, path); value != nil {
			return value
		}
	}
	if value, exists := item[path]; exists && value != nil {
		return value
	}
	return walkNestedMap(item, path)
}

func walkNestedMap(root map[string]any, path string) any {
	if !strings.Contains(path, ".") {
		return root[path]
	}
	var current any = root
	for _, segment := range strings.Split(path, ".") {
		m, ok := current.(map[string]any)
		if !ok {
			return nil
		}
		next, exists := m[segment]
		if !exists || next == nil {
			return nil
		}
		current = next
	}
	return current
}
