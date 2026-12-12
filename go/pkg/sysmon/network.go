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

package sysmon

import (
	"context"
	"math"
	stdnet "net"
	"regexp"

	"github.com/carverauto/serviceradar/go/pkg/hostinventory"
	"github.com/shirou/gopsutil/v3/net"
)

// CollectNetwork gathers network interface statistics.
func CollectNetwork(ctx context.Context) ([]NetworkMetric, error) {
	counters, err := net.IOCountersWithContext(ctx, true) // per-interface
	if err != nil {
		return nil, err
	}

	return filterNetworkCounters(counters, hostinventory.Collect(), hostinventory.ClassifyName), nil
}

// A guest's host-side NIC carries its own traffic. It remains excluded
// from host address selection, like every other internal interface.
var guestPortName = regexp.MustCompile(`^(tap|veth)[1-9][0-9]*i[0-9]+$`)

func isGuestPort(iface hostinventory.Interface) bool {
	return iface.Kind == hostinventory.KindVirtual && iface.Master != "" &&
		iface.Flags&stdnet.FlagLoopback == 0 && guestPortName.MatchString(iface.Name)
}

func hostCounter(iface hostinventory.Interface, indexed bool) (NetworkMetric, bool) {
	known := indexed && iface.Index > 0 && iface.Index <= math.MaxInt32
	guest := known && isGuestPort(iface)
	if iface.IsTrafficInternal() && !guest {
		return NetworkMetric{}, false
	}

	var metric NetworkMetric
	if !known {
		return metric, true
	}
	metric.IfIndex = int32(iface.Index)
	switch {
	case iface.Kind == hostinventory.KindPhysical:
		metric.MAC = iface.HardwareAddr.String()
	case guest, iface.Kind == hostinventory.KindTunnel:
		// Virtual ports have no hardware identity.
	default:
		return metric, true
	}
	metric.Kind = string(iface.Kind)
	metric.OperState = iface.OperState
	// Linux reports UNKNOWN for active TAP and WireGuard devices. Require
	// both administrative UP and a running link before calling one up.
	const running = stdnet.FlagUp | stdnet.FlagRunning
	if metric.OperState == unknownStatus && iface.Flags&running == running {
		metric.OperState = "up"
	}
	return metric, true
}

func filterNetworkCounters(
	counters []net.IOCountersStat,
	inventory []hostinventory.Interface,
	classifyByName func(string) hostinventory.Interface,
) []NetworkMetric {
	byName := make(map[string]hostinventory.Interface, len(inventory))
	for _, iface := range inventory {
		byName[iface.Name] = iface
	}

	metrics := make([]NetworkMetric, 0, len(counters))

	for _, counter := range counters {
		iface, ok := byName[counter.Name]
		if !ok {
			iface = classifyByName(counter.Name)
		}
		metric, include := hostCounter(iface, ok)
		if !include {
			continue
		}
		metric.Interface = counter.Name
		metric.BytesSent = counter.BytesSent
		metric.BytesRecv = counter.BytesRecv
		metric.PacketsSent = counter.PacketsSent
		metric.PacketsRecv = counter.PacketsRecv
		metric.ErrorsIn = counter.Errin
		metric.ErrorsOut = counter.Errout
		metric.DropsIn = counter.Dropin
		metric.DropsOut = counter.Dropout
		metrics = append(metrics, metric)
	}

	return metrics
}
