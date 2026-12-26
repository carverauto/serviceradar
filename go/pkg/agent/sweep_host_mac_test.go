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

package agent

import (
	"context"
	"errors"
	"net/netip"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

var errTestNeighborTable = errors.New("neighbor table unavailable")

// testNeighborMAC is a MAC in the range reserved for documentation.
func testNeighborMAC(last byte) neighborMAC {
	return neighborMAC{0x00, 0x00, 0x5e, 0x00, 0x53, last}
}

// In the fixture's results hosts .0 and .2 answer and hosts .1 and .3 do not. Its
// row budget puts each host in a batch of its own.
func TestEdgeSweepReportsTheMACOfAnsweredOnLinkHosts(t *testing.T) {
	fresh := func(last byte) neighborEntry {
		return neighborEntry{mac: testNeighborMAC(last), confirmedAt: time.Now()}
	}
	first, third := testNeighborMAC(0x10), testNeighborMAC(0x12)

	for _, tc := range []struct {
		name      string
		refused   bool // the lease's core does not accept MACs
		entries   map[string]neighborEntry
		readErr   error
		want      map[string][]byte
		wantReads int
	}{
		{
			name: "only hosts that answered",
			entries: map[string]neighborEntry{
				"192.0.2.0": fresh(0x10), "192.0.2.1": fresh(0x11), "192.0.2.2": fresh(0x12), "192.0.2.3": fresh(0x13),
			},
			want:      map[string][]byte{"192.0.2.0": first[:], "192.0.2.2": third[:]},
			wantReads: 1,
		},
		{
			name:      "no entry for an answered host",
			entries:   map[string]neighborEntry{"192.0.2.0": fresh(0x10)},
			want:      map[string][]byte{"192.0.2.0": first[:]},
			wantReads: 1,
		},
		{
			name: "entry last confirmed before the host answered",
			entries: map[string]neighborEntry{
				"192.0.2.0": {mac: first, confirmedAt: time.Now().Add(-time.Hour)},
				"192.0.2.2": {mac: third},
			},
			want:      map[string][]byte{},
			wantReads: 1,
		},
		{
			name: "interfaces disagree",
			entries: map[string]neighborEntry{
				"192.0.2.0": {mac: first, confirmedAt: time.Now(), ambiguous: true},
			},
			want:      map[string][]byte{},
			wantReads: 1,
		},
		{
			name:      "table unavailable",
			readErr:   errTestNeighborTable,
			want:      map[string][]byte{},
			wantReads: 1,
		},
		{
			name:    "core that would refuse the field",
			refused: true,
			entries: map[string]neighborEntry{"192.0.2.0": fresh(0x10)},
			want:    map[string][]byte{},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, lease, slot, sp := edgeSweepFixture(t)
			lease.AcceptsHostMac = !tc.refused
			reads := 0
			svc := &SweepService{
				config: cfg, logger: logger.NewTestLogger(),
				sweeper: &observingSweep{mockSweeper: &mockSweeper{}, results: edgeSweepResults()},
				readNeighbors: func(time.Time) (neighborTable, error) {
					reads++
					table := neighborTable{}
					for addr, entry := range tc.entries {
						table[netip.MustParseAddr(addr)] = entry
					}
					return table, tc.readErr
				},
			}
			require.NoError(t, svc.runLeaseToSpool(context.Background(), lease, slot, sp, false, sweepSlotClaim{}))

			hosts, macs := spooledHostMACs(t, sp)
			require.Equal(t, 4, hosts)
			require.Equal(t, tc.want, macs)
			require.Equal(t, tc.wantReads, reads)
		})
	}
}

// spooledHostMACs is the number of hosts in the spooled sweep batches, and the MAC
// of each host that carries one.
func spooledHostMACs(t *testing.T, sp *RecordSpool) (hosts int, macs map[string][]byte) {
	t.Helper()
	records, err := sp.Unresolved()
	require.NoError(t, err)

	macs = map[string][]byte{}
	for _, stored := range records {
		record := &edgev1.EdgeRecordV1{}
		require.NoError(t, proto.Unmarshal(stored.Body, record))
		batch := &edgev1.SweepObservationBatchV1{}
		require.NoError(t, proto.Unmarshal(recordBody(t, record), batch))
		require.NoError(t, edgerecord.ValidateSweepObservationBatch(batch))
		for _, h := range batch.GetHosts() {
			hosts++
			addr, ok := netip.AddrFromSlice(h.GetAddress())
			require.True(t, ok)
			if len(h.GetMac()) > 0 {
				macs[addr.String()] = h.GetMac()
			}
		}
	}
	return hosts, macs
}

// accepts_host_mac describes the core behind the capability the held lease signs
// records under, so it changes only with that capability.
func TestSweepLeaseHostMACAcceptanceFollowsTheCapability(t *testing.T) {
	installed := testLeasePush(0, 100, testLeaseSlot(10))
	installed.AcceptsHostMac = true

	require.True(t, mergeSweepLease(installed, testLeasePush(50, 100)).GetAcceptsHostMac(),
		"a push without a capability keeps the installed one")
	require.False(t, mergeSweepLease(installed, testLeasePush(50, 100, testLeaseSlot(60))).GetAcceptsHostMac(),
		"a push signed by a core without the field")
}
