// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
	"strconv"
	"testing"
	"time"

	snmpchecker "github.com/carverauto/serviceradar/go/pkg/agent/snmp"
	"github.com/stretchr/testify/require"
)

func TestSNMPDeviceRowIdentity(t *testing.T) {
	const column = ".1.3.6.1.4.1.6574.2.1.1.6"
	const ifEntry = ".1.3.6.1.2.1.2.2.1"
	const ifXEntry = ".1.3.6.1.2.1.31.1.1.1"
	const ifIn = ifEntry + ".10"
	const ifHC = ifXEntry + ".6"
	for _, tc := range []struct {
		name, configured, measured, index, wantInstance, wantRow string
		ifIndex                                                  int32
	}{
		{"scalar", ".1.3.6.1.2.1.1.3.0", "", "", ".1.3.6.1.2.1.1.3.0", "", 0},
		{"explicit device instance", column + ".7", "", "", column + ".7", "", 0},
		{"first row", column, "", "0", column + ".0", "0", 0},
		{"composite", column, "", "4.2", column + ".4.2", "4.2", 0},
		{"similar composite", column, column + ".4.20", "4.20", column + ".4.20", "4.20", 0},
		{"interface get", ifIn + ".7", "", "", ifIn + ".7", "", 7},
		{"interface walk", ifIn, "", "7", ifIn + ".7", "", 7},
		{"ifEntry table walk", ifEntry, ifIn + ".7", "10.7", ifIn + ".7", "", 7},
		{"ifXEntry table walk", ifXEntry, ifHC + ".7", "6.7", ifHC + ".7", "", 7},
		{"ifTable subtree walk", ".1.3.6.1.2.1.2.2", "", "1.10.7", ifIn + ".7", "", 7},
		{"upgraded interface", ifIn, ifHC + ".7", "7", ifHC + ".7", "", 7},
		{"largest index", ifHC, "", "2147483647", ifHC + ".2147483647", "", 2147483647},
		{"oversized index", ifHC, "", "2147483648", ifHC + ".2147483648", "2147483648", 0},
		{"zero interface index", ifIn + ".0", "", "", ifIn + ".0", "", 0},
		{"unknown column", "1.3.6.1.2.1.2.2.1.29.3", "", "", "1.3.6.1.2.1.2.2.1.29.3", "", 0},
		{"ifXEntry unknown column walk", ifXEntry, ifXEntry + ".20.7", "20.7", ifXEntry + ".20.7", "20.7", 0},
		{"incomplete interface instance", ifIn, "", "", ifIn, "", 0},
		{"invalid interface index", ifHC, "", "4.2", ifHC + ".4.2", "4.2", 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			name := "sample"
			if tc.index != "" {
				name += "::index:" + tc.index
			}
			oid := snmpchecker.OIDConfig{Name: "sample", OID: tc.configured, DataType: snmpchecker.TypeGauge}
			targets := map[string]snmpchecker.TargetStatus{
				"sensor": {HostIP: "192.0.2.15", Target: &snmpchecker.Target{OIDs: []snmpchecker.OIDConfig{oid}}},
			}
			readings := map[string][]snmpchecker.DataPoint{
				"sensor|" + name: {{
					OIDName: name, OID: tc.measured, OIDIndex: tc.index,
					Value: uint64(37), Timestamp: time.Unix(12345, 0),
				}},
			}
			rows := (&PushLoop{}).buildSNMPDrainedResults(targets, readings, "")
			batch, err := buildSNMPMetricBatch(rows, metricEnvelopeContext{})
			require.NoError(t, err)
			require.Len(t, batch.Metrics, 1)
			m := batch.Metrics[0]
			require.Len(t, m.Points, 1)
			p := m.Points[0]
			require.Equal(t, tc.wantInstance, entry(p.Metadata, "oid"))
			require.Equal(t, tc.index, entry(p.Metadata, "oid_index"))
			require.Equal(t, tc.ifIndex, p.IfIndex)
			uid := ""
			if tc.ifIndex > 0 {
				uid = "ifindex:" + strconv.Itoa(int(tc.ifIndex))
			}
			require.Equal(t, uid, p.InterfaceUid)
			require.Equal(t, uid, entry(m.Tags, "interface_uid"))
			require.Equal(t, tc.wantRow, entry(m.Tags, "oid_index"))
			require.Empty(t, entry(m.Tags, "oid"))
		})
	}
}
