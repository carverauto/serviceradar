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
	"net/netip"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// sweepNeighborConfirmWindow is how long before a host's last probe completed the
// kernel may have last confirmed its neighbor entry for the MAC to be reported.
// The kernel uses an entry without checking it again for at most 45 seconds after
// a confirmation (1.5 times the default base_reachable_time of 30 seconds).
const sweepNeighborConfirmWindow = 45 * time.Second

// sweepHostMACMaxBytes is what a MAC adds to an encoded host: tag, length, six
// bytes, and one more byte if the host's own length prefix grows.
const sweepHostMACMaxBytes = 9

type neighborMAC [6]byte

// usable reports whether mac can name one interface: not all-zero, and not a
// group address, which includes broadcast.
func (mac neighborMAC) usable() bool {
	return mac != neighborMAC{} && mac[0]&1 == 0
}

// neighborEntry is what the neighbor table holds for one address.
type neighborEntry struct {
	mac neighborMAC
	// confirmedAt is when the kernel last had proof that mac answers for the
	// address, from an ARP reply or from TCP progress; zero when it has none.
	confirmedAt time.Time
	// ambiguous is set when interfaces hold different MACs for the address.
	ambiguous bool
}

type neighborTable map[netip.Addr]neighborEntry

// neighborReader reads the IPv4 neighbor table. now is the time of the read, which
// the kernel's entry ages count back from.
type neighborReader func(now time.Time) (neighborTable, error)

// sweepHostMACs adds MACs to the hosts of one leased run.
//
// An entry is used only if the kernel confirmed it around the time the host
// answered. Being present is not enough: a stale entry can still name the previous
// holder of the address, and a probe sent to that MAC can be answered by the new
// holder when the previous one forwards packets. The kernel re-checks a stale entry
// about five seconds after a probe uses it, so a host read before that has no MAC
// in this run. When the address changes hands the old entry fails that check, and
// the new holder's entry is freshly confirmed when it first answers.
//
// Every scan mode sends through the kernel's IP output, raw SYN packets included,
// so each on-link probe uses the neighbor table. A host behind a router, and the
// agent's own address, have no entry.
type sweepHostMACs struct {
	read   neighborReader
	log    logger.Logger
	table  neighborTable
	readAt time.Time
	failed bool
}

func newSweepHostMACs(read neighborReader, log logger.Logger) *sweepHostMACs {
	if read == nil {
		read = readKernelNeighbors
	}
	return &sweepHostMACs{read: read, log: log}
}

// stamp sets the MAC of each host in batch that answered and has a usable neighbor
// entry. The table is read at most once per batch, and one read serves every batch
// whose hosts had all answered by then. After a failed read the run reports no MACs.
func (m *sweepHostMACs) stamp(batch *edgev1.SweepObservationBatchV1) {
	if m == nil || m.failed {
		return
	}

	var latest time.Time
	for _, h := range batch.GetHosts() {
		if at := sweepHostProbedAt(batch, h); sweepHostAnswered(h) && at.After(latest) {
			latest = at
		}
	}
	if latest.IsZero() {
		return
	}

	if !m.readAt.After(latest) {
		now := time.Now()
		table, err := m.read(now)
		if err != nil {
			m.failed = true
			m.log.Debug().Err(err).Msg("Neighbor table unavailable; sweep reports no host MACs")
			return
		}
		m.table, m.readAt = table, now
	}

	for _, h := range batch.GetHosts() {
		if !sweepHostAnswered(h) {
			continue
		}
		addr, ok := netip.AddrFromSlice(h.GetAddress())
		if !ok {
			continue
		}
		entry, ok := m.table[addr]
		if !ok || entry.ambiguous || !entry.mac.usable() ||
			entry.confirmedAt.Before(sweepHostProbedAt(batch, h).Add(-sweepNeighborConfirmWindow)) {
			continue
		}
		h.Mac = entry.mac[:]
	}
}

// sweepHostAnswered is the availability rule core applies to the observation.
func sweepHostAnswered(h *edgev1.SweepHostObservationV1) bool {
	return h.GetIcmp().GetTargetReached() || len(h.GetOpenPorts()) > 0
}

// sweepHostProbedAt is when the host's last check completed.
func sweepHostProbedAt(batch *edgev1.SweepObservationBatchV1, h *edgev1.SweepHostObservationV1) time.Time {
	return time.Unix(0, batch.GetObservedAtUnixNano()+h.GetObservedAtDeltaNano())
}
