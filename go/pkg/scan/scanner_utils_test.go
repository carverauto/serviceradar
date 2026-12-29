/*
 * Copyright 2025 Carver Automation Corporation.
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

package scan

import (
	"slices"
	"testing"
)

func TestExpandCIDR_IncludesAllPrefixAddresses(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name string
		cidr string
		want []string
	}{
		{
			name: "ipv4 /32",
			cidr: "192.168.7.16/32",
			want: []string{"192.168.7.16"},
		},
		{
			name: "ipv4 /31 point-to-point",
			cidr: "192.0.2.0/31",
			want: []string{"192.0.2.0", "192.0.2.1"},
		},
		{
			name: "ipv4 /30 includes endpoints",
			cidr: "192.168.7.16/30",
			want: []string{"192.168.7.16", "192.168.7.17", "192.168.7.18", "192.168.7.19"},
		},
		{
			name: "ipv4 max address /32 does not loop",
			cidr: "255.255.255.255/32",
			want: []string{"255.255.255.255"},
		},
		{
			name: "ipv6 /126",
			cidr: "2001:db8::/126",
			want: []string{"2001:db8::", "2001:db8::1", "2001:db8::2", "2001:db8::3"},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			got, err := ExpandCIDR(tt.cidr)
			if err != nil {
				t.Fatalf("ExpandCIDR(%q) unexpected error: %v", tt.cidr, err)
			}

			if !slices.Equal(got, tt.want) {
				t.Fatalf("ExpandCIDR(%q) = %v, want %v", tt.cidr, got, tt.want)
			}
		})
	}
}

func TestExpandCIDR_IPv4Slash24IncludesAll256Addresses(t *testing.T) {
	t.Parallel()

	got, err := ExpandCIDR("192.0.2.0/24")
	if err != nil {
		t.Fatalf("ExpandCIDR unexpected error: %v", err)
	}

	if len(got) != 256 {
		t.Fatalf("len(ExpandCIDR(/24)) = %d, want 256", len(got))
	}

	if got[0] != "192.0.2.0" || got[255] != "192.0.2.255" {
		t.Fatalf("endpoints = [%s, %s], want [192.0.2.0, 192.0.2.255]", got[0], got[255])
	}
}

func TestExpandCIDR_Invalid(t *testing.T) {
	t.Parallel()

	if _, err := ExpandCIDR("not-a-cidr"); err == nil {
		t.Fatal("expected error for invalid CIDR")
	}
}
