package main

import (
	"reflect"
	"testing"
)

func TestAWXIntegrationIDIsControllerScoped(t *testing.T) {
	// The whole point: two hosts named the same on different controllers must
	// not collapse. Under the old hostname-derived key both minted
	// "awx:host:pve01".
	a := awxIntegrationID("farm01", 7)
	b := awxIntegrationID("tonka01", 7)

	if a != "awx:v2:farm01:host:7" {
		t.Fatalf("unexpected integration id: %q", a)
	}

	if a == b {
		t.Fatalf("controllers must not share an integration id: %q", a)
	}

	if got := awxIntegrationID("", 7); got != "" {
		t.Fatalf("blank controller must not mint an id, got %q", got)
	}

	if got := awxIntegrationID("farm01", 0); got != "" {
		t.Fatalf("missing host id must not mint an id, got %q", got)
	}
}

func TestAWXHostMACsFromProxmoxConfigString(t *testing.T) {
	vars := `{"ansible_host":"192.168.2.44",
	          "proxmox_net0":"virtio=BC:24:11:53:84:67,bridge=vmbr0,tag=10",
	          "proxmox_net1":"virtio=bc:24:11:d4:f6:81,bridge=vmbr1"}`

	got := awxHostMACs(vars)
	want := []string{"BC:24:11:53:84:67", "BC:24:11:D4:F6:81"}

	if !reflect.DeepEqual(got, want) {
		t.Fatalf("macs = %#v, want %#v", got, want)
	}
}

func TestAWXHostMACsFromMapping(t *testing.T) {
	vars := `{"proxmox_net0":{"hwaddr":"bc-24-11-53-84-67","bridge":"vmbr0"}}`

	got := awxHostMACs(vars)
	if !reflect.DeepEqual(got, []string{"BC:24:11:53:84:67"}) {
		t.Fatalf("macs = %#v", got)
	}
}

func TestAWXHostMACsIgnoresEverythingElse(t *testing.T) {
	cases := map[string]string{
		"empty":            "",
		"yaml not json":    "ansible_host: 10.0.0.1\n",
		"malformed json":   `{"proxmox_net0":`,
		"no nic keys":      `{"ansible_host":"10.0.0.1","ansible_user":"root"}`,
		"invalid mac":      `{"proxmox_net0":"virtio=not-a-mac,bridge=vmbr0"}`,
		"non-contiguous":   `{"proxmox_net1":"virtio=BC:24:11:53:84:67"}`,
		"loopback listing": `{"proxmox_lxc_interfaces":[{"name":"lo","hwaddr":"00:00:00:00:00:00"}]}`,
	}

	for name, vars := range cases {
		t.Run(name, func(t *testing.T) {
			if got := awxHostMACs(vars); len(got) != 0 {
				t.Fatalf("expected no macs, got %#v", got)
			}
		})
	}
}

func TestAWXHostMACsDedupes(t *testing.T) {
	vars := `{"proxmox_net0":"virtio=BC:24:11:53:84:67","proxmox_net1":"virtio=bc:24:11:53:84:67"}`

	if got := awxHostMACs(vars); len(got) != 1 {
		t.Fatalf("expected one deduped mac, got %#v", got)
	}
}

func TestBuildDiscoveredHostEmitsIdentityChannels(t *testing.T) {
	cfg := InventorySyncControllerConfig{ControllerID: "farm01", ControllerName: "Farm"}
	inv := awxInventoryRow{ID: 3, Name: "prod"}
	host := awxHostRow{
		ID:        7,
		Name:      "ns01",
		Enabled:   true,
		Variables: `{"ansible_host":"192.168.2.44","proxmox_net0":"virtio=BC:24:11:53:84:67"}`,
	}

	device := buildDiscoveredHost(cfg, inv, host)

	if got := device.Metadata["integration_id"]; got != "awx:v2:farm01:host:7" {
		t.Fatalf("integration_id = %#v", got)
	}

	if legacy, present := device.Metadata["legacy_integration_ids"]; present {
		t.Fatalf("must not emit legacy_integration_ids, got %#v", legacy)
	}

	macs, ok := device.Metadata["mac_addresses"].([]string)
	if !ok || !reflect.DeepEqual(macs, []string{"BC:24:11:53:84:67"}) {
		t.Fatalf("mac_addresses = %#v", device.Metadata["mac_addresses"])
	}

	// The AWX join block the reconciler resolves against must survive intact.
	awxBlock, ok := device.Metadata["awx"].(map[string]any)
	if !ok || awxBlock["host_id"] != 7 || awxBlock["controller_id"] != "farm01" {
		t.Fatalf("awx metadata block = %#v", device.Metadata["awx"])
	}
}

func TestBuildDiscoveredHostEmitsLegacySSHHostIP(t *testing.T) {
	cfg := InventorySyncControllerConfig{ControllerID: "farm01"}
	inv := awxInventoryRow{ID: 1, Name: "prod"}
	host := awxHostRow{
		ID:        8,
		Name:      "db01",
		Enabled:   true,
		Variables: `{"ansible_host":"db01.example.org","ansible_ssh_host":"10.0.0.5"}`,
	}

	device := buildDiscoveredHost(cfg, inv, host)

	if device.IP != "10.0.0.5" {
		t.Fatalf("ip = %q, want the ansible_ssh_host address", device.IP)
	}
	if device.Hostname != "db01" {
		t.Fatalf("hostname = %q, want the AWX name", device.Hostname)
	}
	if got := device.Metadata["integration_id"]; got != "awx:v2:farm01:host:8" {
		t.Fatalf("integration_id = %#v", got)
	}
}

// Hosts from static or SCM inventories carry no NIC data anywhere. They must
// still get a source key, and must NOT get a fabricated hardware anchor -- there
// is no honest way to link those to an agent-discovered twin.
func TestBuildDiscoveredHostWithoutNICDataEmitsNoMAC(t *testing.T) {
	cfg := InventorySyncControllerConfig{ControllerID: "farm01"}
	host := awxHostRow{ID: 9, Name: "sr-win-test01", Variables: `{"ansible_host":"192.168.2.126"}`}

	device := buildDiscoveredHost(cfg, awxInventoryRow{ID: 1}, host)

	if _, present := device.Metadata["mac_addresses"]; present {
		t.Fatalf("must not invent a MAC: %#v", device.Metadata["mac_addresses"])
	}

	if got := device.Metadata["integration_id"]; got != "awx:v2:farm01:host:9" {
		t.Fatalf("integration_id = %#v", got)
	}
}

func TestBuildDiscoveredHostEmitsProxmoxLinkMetadata(t *testing.T) {
	cfg := InventorySyncControllerConfig{ControllerID: "farm01", ControllerName: "Farm"}
	inv := awxInventoryRow{ID: 3, Name: "proxmox-inv"}
	host := awxHostRow{
		ID:        12,
		Name:      "vm104",
		Enabled:   true,
		Variables: `{"ansible_host":"192.0.2.104","proxmox_vmid":104,"proxmox_node":"pve01","proxmox_vmtype":"qemu","proxmox_net0":"virtio=BC:24:11:53:84:67,bridge=vmbr0"}`,
	}

	device := buildDiscoveredHost(cfg, inv, host)

	if device.IP != "192.0.2.104" {
		t.Fatalf("ip = %q, want 192.0.2.104", device.IP)
	}
	if device.MAC != "BC:24:11:53:84:67" {
		t.Fatalf("mac = %q, want BC:24:11:53:84:67", device.MAC)
	}

	awxBlock, ok := device.Metadata["awx"].(map[string]any)
	if !ok {
		t.Fatalf("awx metadata block missing: %#v", device.Metadata["awx"])
	}
	if awxBlock["proxmox_vmid"] != 104 || awxBlock["proxmox_node"] != "pve01" || awxBlock["proxmox_vmtype"] != "qemu" {
		t.Fatalf("unexpected proxmox metadata in awx block: %#v", awxBlock)
	}
}

func TestAWXProxmoxRefReadsOnlyRootYAMLKeys(t *testing.T) {
	cases := map[string]string{
		"uniformly indented root": "  proxmox_vmid: 207\n  proxmox_node: pve-01\n  ansible_host: 192.0.2.107\n",
		"nested child mapping": "---\nproxmox_vmid: 207\nproxmox_node: pve-01\n" +
			"backup:\n  proxmox_vmid: 999\n  proxmox_node: pve-09\n",
	}

	for name, vars := range cases {
		t.Run(name, func(t *testing.T) {
			vmid, node, _ := awxProxmoxRef(vars)
			if vmid != 207 || node != "pve-01" {
				t.Fatalf("awxProxmoxRef(%q) = (%d, %q), want (207, \"pve-01\")", vars, vmid, node)
			}
		})
	}

	if vmid, node, _ := awxProxmoxRef("backup:\n  proxmox_vmid: 999\n  proxmox_node: pve-09\n"); vmid != 0 || node != "" {
		t.Fatalf("nested-only keys must not be read, got (%d, %q)", vmid, node)
	}
}

func TestAWXAnsibleHostReadsOnlyRootYAMLKeys(t *testing.T) {
	cases := map[string]string{
		"nested before root":   "backup:\n  ansible_host: 192.0.2.20\nansible_host: 192.0.2.21\n",
		"nested ssh host":      "backup:\n  ansible_ssh_host: 192.0.2.20\nansible_ssh_host: 192.0.2.21\n",
		"root host precedence": "ansible_ssh_host: 192.0.2.22\nansible_host: 192.0.2.21\n",
	}

	for name, vars := range cases {
		t.Run(name, func(t *testing.T) {
			if got := extractAnsibleHostFromVariables(vars); got != "192.0.2.21" {
				t.Fatalf("extractAnsibleHostFromVariables(%q) = %q, want 192.0.2.21", vars, got)
			}
		})
	}
}

func TestAWXProxmoxRefSkipsCommentedDocumentMarker(t *testing.T) {
	for _, marker := range []string{"--- # inventory", "---\t", "... # end"} {
		vars := marker + "\n  proxmox_vmid: 207\n  proxmox_node: pve-01\n  proxmox_net0: virtio=00:00:5E:00:53:14\n"
		vmid, node, _ := awxProxmoxRef(vars)
		if vmid != 207 || node != "pve-01" {
			t.Fatalf("awxProxmoxRef(%q) = (%d, %q), want (207, \"pve-01\")", vars, vmid, node)
		}
	}
}

func TestAWXYAMLScalarsDropWhitespaceComments(t *testing.T) {
	cases := map[string]string{
		"tab comment":           "ansible_host: 192.0.2.21\t# management\n",
		"space comment":         "ansible_host: 192.0.2.21 # management\n",
		"double quoted comment": "ansible_host: \"192.0.2.21\"\t# management\n",
		"single quoted":         "ansible_ssh_host: '192.0.2.21'\n",
	}

	for name, vars := range cases {
		t.Run(name, func(t *testing.T) {
			if got := extractAnsibleHostFromVariables(vars); got != "192.0.2.21" {
				t.Fatalf("extractAnsibleHostFromVariables(%q) = %q, want 192.0.2.21", vars, got)
			}
		})
	}

	vmid, node, _ := awxProxmoxRef("proxmox_vmid: 207\t# guest\nproxmox_node: pve-01\t# node\n")
	if vmid != 207 || node != "pve-01" {
		t.Fatalf("awxProxmoxRef = (%d, %q), want (207, \"pve-01\")", vmid, node)
	}
}
