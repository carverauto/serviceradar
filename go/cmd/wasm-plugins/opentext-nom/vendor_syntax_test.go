package main

import "testing"

func TestMapVendorSyntax(t *testing.T) {
	cases := []struct {
		name string
		meta naDeviceMeta
		want string
	}{
		{name: "ios xe driver", meta: naDeviceMeta{Driver: "Cisco IOS-XE", Vendor: "Cisco"}, want: "cisco_iosxe"},
		{name: "ios xr driver before ios", meta: naDeviceMeta{Driver: "Cisco IOS XR"}, want: "cisco_iosxr"},
		{name: "nxos driver", meta: naDeviceMeta{Driver: "Cisco NX-OS"}, want: "cisco_nxos"},
		{name: "ios from vendor+model", meta: naDeviceMeta{Vendor: "Cisco", Model: "C9300-48P"}, want: "cisco_ios"},
		{name: "ios xe os overrides c9300 model", meta: naDeviceMeta{Vendor: "Cisco", Model: "C9300-48P", OS: "IOS-XE 17.9.4"}, want: "cisco_iosxe"},
		{name: "cisco crs model scoped to cisco", meta: naDeviceMeta{Vendor: "Cisco", Model: "CRS-X"}, want: "cisco_iosxr"},
		{name: "mikrotik crs326 with routeros", meta: naDeviceMeta{Vendor: "MikroTik", OS: "RouterOS 7.15", Model: "CRS326-24G-2S+"}, want: "mikrotik_routeros"},
		{name: "mikrotik crs326 driver", meta: naDeviceMeta{Driver: "MikroTik CRS326 RouterOS"}, want: "mikrotik_routeros"},
		{name: "bare crs326 without vendor", meta: naDeviceMeta{Model: "CRS326-24G-2S+"}, want: ""},
		{name: "arista eos", meta: naDeviceMeta{Driver: "Arista EOS"}, want: "arista_eos"},
		{name: "juniper junos", meta: naDeviceMeta{Vendor: "Juniper", OS: "Junos OS 23.4R1"}, want: "juniper_junos"},
		{name: "paloalto panos", meta: naDeviceMeta{Driver: "Palo Alto PAN-OS"}, want: "paloalto_panos"},
		{name: "fortinet fortios", meta: naDeviceMeta{Vendor: "Fortinet", Model: "FortiGate-100F"}, want: "fortinet_fortios"},
		{name: "aruba aos-cx before procurve", meta: naDeviceMeta{Driver: "Aruba AOS-CX"}, want: "aruba_aos_cx"},
		{name: "hp procurve", meta: naDeviceMeta{Driver: "HP ProCurve"}, want: "hp_procurve"},
		{name: "nokia sros", meta: naDeviceMeta{Driver: "Nokia SR OS"}, want: "nokia_sros"},
		{name: "f5 bigip", meta: naDeviceMeta{Driver: "F5 BIG-IP TMOS"}, want: "f5_bigip"},
		{name: "unknown omitted", meta: naDeviceMeta{Vendor: "AcmeNet", Model: "F500-CRS"}, want: ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := mapVendorSyntax(tc.meta); got != tc.want {
				t.Fatalf("mapVendorSyntax(%+v) = %q, want %q", tc.meta, got, tc.want)
			}
		})
	}
}
