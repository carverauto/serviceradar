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

package mapper

import (
	"testing"
	"unicode/utf8"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestProcessCDPPDUFormatsBinaryAndTextOctetStrings(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name      string
		deviceID  []byte
		port      []byte
		wantName  string
		wantChass string
		wantPort  string
	}{
		{
			name:      "6-byte binary MAC device ID and port",
			deviceID:  []byte{0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee},
			port:      []byte{0x02, 0x10, 0x20, 0x30, 0x40, 0x50},
			wantName:  "02:aa:bb:cc:dd:ee",
			wantChass: "02:aa:bb:cc:dd:ee",
			wantPort:  "02:10:20:30:40:50",
		},
		{
			name:      "6-byte binary MAC preserves trailing zero byte",
			deviceID:  []byte{0x02, 0x00, 0x5e, 0x00, 0x53, 0x00},
			port:      []byte("Gi1/0/24"),
			wantName:  "02:00:5e:00:53:00",
			wantChass: "02:00:5e:00:53:00",
			wantPort:  "Gi1/0/24",
		},
		{
			name:      "6-char printable ASCII hostname stays text",
			deviceID:  []byte("core01"),
			port:      []byte("eth0/1"),
			wantName:  "core01",
			wantChass: "core01",
			wantPort:  "eth0/1",
		},
		{
			name:      "printable text trims trailing NUL bytes and whitespace",
			deviceID:  []byte("sw-edge-01\x00"),
			port:      []byte("eth1\x00\x00"),
			wantName:  "sw-edge-01",
			wantChass: "sw-edge-01",
			wantPort:  "eth1",
		},
		{
			name:      "non-6-byte binary octet string formats as colon hex",
			deviceID:  []byte{0xff, 0x01, 0x02, 0x03},
			port:      []byte{0xfe, 0x80, 0x00, 0x01, 0x02, 0x03, 0x00},
			wantName:  "ff:01:02:03",
			wantChass: "ff:01:02:03",
			wantPort:  "fe:80:00:01:02:03:00",
		},
		{
			name:      "all-NUL device ID leaves device fields empty when port is present",
			deviceID:  []byte{0x00, 0x00, 0x00, 0x00, 0x00, 0x00},
			port:      []byte("  port-9 \x00"),
			wantName:  "",
			wantChass: "",
			wantPort:  "port-9",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			engine := &DiscoveryEngine{}
			job := &DiscoveryJob{ID: "synthetic-cdp", Results: &DiscoveryResults{}}
			linkMap := make(map[string]*TopologyLink)

			require.NoError(t, engine.processCDPPDU(gosnmp.SnmpPDU{
				Name:  oidCDPCacheTable + ".6.12.1",
				Type:  gosnmp.OctetString,
				Value: tt.deviceID,
			}, linkMap, "192.0.2.10", job))
			require.NoError(t, engine.processCDPPDU(gosnmp.SnmpPDU{
				Name:  oidCDPCacheTable + ".7.12.1",
				Type:  gosnmp.OctetString,
				Value: tt.port,
			}, linkMap, "192.0.2.10", job))

			links, err := engine.finalizeCDPLinks(linkMap, job)
			require.NoError(t, err)
			require.Len(t, links, 1)

			assert.Equal(t, tt.wantName, links[0].NeighborSystemName)
			assert.Equal(t, tt.wantChass, links[0].NeighborChassisID)
			assert.Equal(t, tt.wantPort, links[0].NeighborPortID)
			assert.Equal(t, tt.wantPort, links[0].NeighborPortDescr)
			assert.True(t, utf8.ValidString(links[0].NeighborSystemName))
			assert.True(t, utf8.ValidString(links[0].NeighborChassisID))
			assert.True(t, utf8.ValidString(links[0].NeighborPortID))
		})
	}
}

func TestProcessCDPPDUIgnoresNonByteOctetStringValues(t *testing.T) {
	t.Parallel()

	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{ID: "synthetic-cdp", Results: &DiscoveryResults{}}
	linkMap := make(map[string]*TopologyLink)

	for _, suffix := range []string{"6", "7", "4"} {
		require.NoError(t, engine.processCDPPDU(gosnmp.SnmpPDU{
			Name:  oidCDPCacheTable + "." + suffix + ".12.1",
			Type:  gosnmp.OctetString,
			Value: "unexpected-string",
		}, linkMap, "192.0.2.10", job))
	}

	_, err := engine.finalizeCDPLinks(linkMap, job)
	assert.ErrorIs(t, err, ErrNoCDPNeighborsFound)
}
