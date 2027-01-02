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
	if driver := normalizeSyntaxToken(meta.Driver); driver != "" {
		if syntax := matchExplicitSyntax(driver); syntax != "" {
			return syntax
		}
		if syntax := matchModelSyntax(driver, driver); syntax != "" {
			return syntax
		}
	}

	vendor := normalizeSyntaxToken(meta.Vendor)
	osInfo := normalizeSyntaxToken(meta.OS)
	if vendorOS := strings.TrimSpace(vendor + " " + osInfo); vendorOS != "" {
		if syntax := matchExplicitSyntax(vendorOS); syntax != "" {
			return syntax
		}
	}

	if model := normalizeSyntaxToken(meta.Model); model != "" {
		return matchModelSyntax(vendor, model)
	}
	return ""
}

func normalizeSyntaxToken(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.NewReplacer("_", " ", "-", " ", "/", " ", ".", " ").Replace(s)
	return strings.Join(strings.Fields(s), " ")
}

func matchExplicitSyntax(s string) string {
	switch {
	case containsAny(s, "ios xr", "iosxr"):
		return "cisco_iosxr"
	case containsAny(s, "ios xe", "iosxe"):
		return "cisco_iosxe"
	case containsAny(s, "nx os", "nxos"):
		return "cisco_nxos"
	case containsAny(s, "cisco ios"):
		return "cisco_ios"
	case containsWord(s, "arista") || containsWord(s, "eos"):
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
	case containsWord(s, "f5") || containsAny(s, "big ip", "bigip", "tmos"):
		return "f5_bigip"
	case containsWord(s, "vyos"):
		return "vyos"
	default:
		return ""
	}
}

func matchModelSyntax(vendor, model string) string {
	isCisco := strings.Contains(vendor, "cisco")
	ciscoOrUnset := vendor == "" || isCisco
	switch {
	case isCisco && (containsAny(model, "asr 9", "asr9", "ncs 5", "ncs5") || containsWord(model, "crs")):
		return "cisco_iosxr"
	case ciscoOrUnset && containsWord(model, "nexus"):
		return "cisco_nxos"
	case ciscoOrUnset && containsAny(model, "catalyst", "c2960", "c3560", "c3750", "c3850", "c9200", "c9300", "isr4", "isr 4"):
		return "cisco_ios"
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
		if value := lookupFieldsValue(fields, path); value != nil {
			return value
		}
	}
	if value, exists := item[path]; exists && value != nil {
		return value
	}
	return walkNestedMap(item, path)
}

func lookupFieldsValue(fields map[string]any, path string) any {
	if value, exists := fields[path]; exists && value != nil {
		return value
	}
	if strings.HasPrefix(path, "metadata.") {
		rest := strings.TrimPrefix(path, "metadata.")
		if dot := strings.IndexByte(rest, '.'); dot > 0 {
			if sub, ok := fields["metadata."+rest[:dot]].(map[string]any); ok {
				if value := walkNestedMap(sub, rest[dot+1:]); value != nil {
					return value
				}
			}
		}
	}
	return walkNestedMap(fields, path)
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
