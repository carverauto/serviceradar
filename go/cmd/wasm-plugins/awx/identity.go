package main

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
)

// Identity emission for AWX-discovered hosts.
//
// Two separate concerns live here, and conflating them is the mistake this file
// exists to avoid:
//
//   - awxIntegrationID is a SOURCE KEY. It makes an AWX host addressable and
//     stable across renames. It is deliberately scoped to the controller, and it
//     will never cross-link an AWX host to the same machine discovered by an
//     agent or by Proxmox. That is correct: a database primary key is not
//     evidence about hardware.
//   - awxHostMACs reports configured NICs. Core decides which MACs can
//     identify hardware and excludes locally administered addresses.
//
// Neither the Proxmox node name nor the VMID is identity. Proxmox clusters reuse
// both, and AWX does not say which cluster a host came from, so they are emitted
// as descriptive metadata that core uses only to narrow guest candidates.
//
// What must never be added here is a lookup that finds a device with a matching
// hostname and borrows its MAC. That would mint a `:mac` identifier
// indistinguishable from a real observation and defeat the distinct-MAC veto
// that exists to keep separate hardware separate.

// awxIntegrationID builds the canonical source key for an AWX host.
//
// The controller and host ID survive renames and address changes. Names
// can collide across controllers and must never substitute for this pair.
func awxIntegrationID(controllerID string, hostID int) string {
	controllerID = strings.TrimSpace(controllerID)
	if controllerID == "" || hostID <= 0 {
		return ""
	}

	return fmt.Sprintf("awx:v2:%s:host:%s", controllerID, strconv.Itoa(hostID))
}

// awxLegacyIDs emits both historical hostname spellings for older cores.
// Current core discards these keys before identity resolution.
func awxLegacyIDs(emittedHostname, awxHostName, integrationID string) []string {
	var out []string

	seen := make(map[string]bool)
	for _, name := range []string{emittedHostname, awxHostName} {
		name = strings.TrimSpace(name)
		if name == "" {
			continue
		}

		legacy := "awx:host:" + name
		if legacy == integrationID || seen[legacy] {
			continue
		}

		seen[legacy] = true
		out = append(out, legacy)
	}

	return out
}

// awxHostMACs extracts NIC MACs that AWX already holds in a host's variables.
//
// No extra API call is possible here even if we wanted one: the agent pins
// scheduled inventory_sync HTTP to /api/v2/inventories/ and denies everything
// else before origin resolution, so /api/v2/hosts/<id>/ansible_facts/ is
// unreachable. Host variables are already fetched and already parsed on every
// run, which is why this is the only route to a real anchor.
//
// Only CONFIGURED NIC entries (proxmox_net0, proxmox_net1, ...) are read. The
// per-interface fact lists that some inventories also write include loopback,
// CNI/overlay and docker bridges, whose ephemeral or locally-administered
// addresses would risk collapsing distinct hosts. This mirrors the filter the
// proxmox plugin applies via ConfigKey.
func awxHostMACs(variables string) []string {
	decoded := parseAWXVariables(variables)
	if len(decoded) == 0 {
		return nil
	}

	seen := make(map[string]bool)

	var out []string
	for index := 0; ; index++ {
		value, ok := decoded["proxmox_net"+strconv.Itoa(index)]
		if !ok {
			// Config keys are contiguous from net0; stop at the first gap so a
			// stray unrelated key cannot extend the scan indefinitely.
			break
		}

		mac := macFromNICValue(value)
		if mac == "" || seen[mac] {
			continue
		}

		seen[mac] = true
		out = append(out, mac)
	}

	return out
}

func parseAWXVariables(variables string) map[string]any {
	trimmed := strings.TrimSpace(variables)
	if trimmed == "" {
		return nil
	}

	if strings.HasPrefix(trimmed, "{") {
		var decoded map[string]any
		if err := json.Unmarshal([]byte(trimmed), &decoded); err == nil {
			return decoded
		}
		return nil
	}

	decoded := make(map[string]any)
	root := ""
	rootFound := false
	for _, raw := range strings.Split(variables, "\n") {
		raw = strings.TrimRight(raw, "\r")
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") || isYAMLDocumentMarker(line) {
			continue
		}
		indent := raw[:len(raw)-len(strings.TrimLeft(raw, " \t"))]
		if !rootFound {
			root, rootFound = indent, true
		}
		if indent != root {
			continue
		}
		key, rawVal, found := strings.Cut(line, ":")
		if !found {
			continue
		}
		key = strings.TrimSpace(key)
		val := yamlScalar(strings.TrimSpace(rawVal))
		if key != "" && val != "" {
			decoded[key] = val
		}
	}

	return decoded
}

func yamlScalar(val string) string {
	if val != "" && (val[0] == '"' || val[0] == '\'') {
		if end := strings.IndexByte(val[1:], val[0]); end >= 0 {
			return strings.TrimSpace(val[1 : end+1])
		}
		return ""
	}
	for i := 0; i < len(val); i++ {
		if val[i] == '#' && (i == 0 || val[i-1] == ' ' || val[i-1] == '\t') {
			return strings.TrimSpace(val[:i])
		}
	}
	return val
}

func isYAMLDocumentMarker(line string) bool {
	for _, marker := range []string{"---", "..."} {
		if rest, ok := strings.CutPrefix(line, marker); ok && (rest == "" || rest[0] == ' ' || rest[0] == '\t') {
			return true
		}
	}
	return false
}

func awxProxmoxRef(variables string) (int, string, string) {
	decoded := parseAWXVariables(variables)
	if len(decoded) == 0 {
		return 0, "", ""
	}

	var vmid int
	switch raw := decoded["proxmox_vmid"].(type) {
	case float64:
		if raw > 0 {
			vmid = int(raw)
		}
	case int:
		if raw > 0 {
			vmid = raw
		}
	case string:
		if parsed, err := strconv.Atoi(strings.TrimSpace(raw)); err == nil && parsed > 0 {
			vmid = parsed
		}
	}

	node, _ := decoded["proxmox_node"].(string)
	node = strings.TrimSpace(node)

	vmtype, _ := decoded["proxmox_vmtype"].(string)
	if vmtype == "" {
		vmtype, _ = decoded["proxmox_type"].(string)
	}
	vmtype = strings.TrimSpace(vmtype)

	return vmid, node, vmtype
}

// awxHostIsReportable reports whether inventory_sync emits an AWX host. It skips
// a hostname-only entry: one whose variables declare no IP
// ansible_host/ansible_ssh_host, no configured NIC MAC and no Proxmox guest
// reference.
//
// Reporting keeps memberships current even when the host has no MAC that
// can link it to another device. Omitting it from a complete aggregate
// could expire its membership and retire its AWX record.
//
// Hostname agreement is never identity (#4734), so a DNS-name ansible_host
// does not make a host reportable.
func awxHostIsReportable(host awxHostRow) bool {
	for _, candidate := range extractAnsibleHostsFromVariables(host.Variables) {
		if isProbablyIP(candidate) {
			return true
		}
	}

	if len(awxHostMACs(host.Variables)) > 0 {
		return true
	}

	vmid, node, _ := awxProxmoxRef(host.Variables)
	return vmid > 0 && node != ""
}

// macFromNICValue reads a MAC out of one NIC entry, which inventories write
// either as a mapping or as Proxmox's own comma-separated config string
// ("virtio=BC:24:11:53:84:67,bridge=vmbr0,tag=10").
func macFromNICValue(value any) string {
	switch typed := value.(type) {
	case map[string]any:
		for _, key := range nicMACKeys {
			if raw, ok := typed[key].(string); ok {
				if mac := normalizeMACForOutput(raw); mac != "" {
					return mac
				}
			}
		}

		return ""
	case string:
		return macFromNICConfigString(typed)
	default:
		return ""
	}
}

func macFromNICConfigString(config string) string {
	values := make(map[string]string)

	for _, part := range strings.Split(config, ",") {
		key, rest, found := strings.Cut(part, "=")
		if !found {
			continue
		}

		values[strings.ToLower(strings.TrimSpace(key))] = strings.TrimSpace(rest)
	}

	for _, key := range nicMACKeys {
		if mac := normalizeMACForOutput(values[key]); mac != "" {
			return mac
		}
	}

	// Proxmox writes the address against the NIC model when no explicit hwaddr
	// key is present, e.g. "virtio=BC:24:11:53:84:67".
	for _, model := range nicModelKeys {
		if mac := normalizeMACForOutput(values[model]); mac != "" {
			return mac
		}
	}

	return ""
}

var (
	nicMACKeys   = []string{"hwaddr", "macaddr", "mac"}
	nicModelKeys = []string{
		"virtio", "e1000", "e1000e", "rtl8139", "vmxnet3",
		"ne2k_pci", "i82551", "i82557b", "i82559er",
	}
)

// normalizeMACForOutput renders a MAC as canonical colon-uppercase, or "" when
// the value is not a 48-bit address.
func normalizeMACForOutput(value string) string {
	key := normalizeMACKey(value)
	if key == "" {
		return ""
	}

	parts := make([]string, 0, 6)
	for i := 0; i < len(key); i += 2 {
		parts = append(parts, key[i:i+2])
	}

	return strings.Join(parts, ":")
}

func normalizeMACKey(value string) string {
	value = strings.ToUpper(strings.TrimSpace(value))
	value = strings.NewReplacer(":", "", "-", "", ".", "").Replace(value)

	if len(value) != 12 {
		return ""
	}

	for _, r := range value {
		if !((r >= '0' && r <= '9') || (r >= 'A' && r <= 'F')) {
			return ""
		}
	}

	return value
}
