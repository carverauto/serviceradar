package mapper

import (
	"fmt"
	"strings"
)

// Keep the rank even when two peers disagree. An empty name at a nonzero
// rank means a conflict and must survive duplicate observations at that rank.
type portNameRank uint8

const (
	portIndex portNameRank = iota + 1
	portController
	portDescription
	portNative
)

type portName struct {
	name string
	rank portNameRank
}

func (p portName) merge(other portName) portName {
	switch {
	case other.rank > p.rank:
		return other
	case other.rank == p.rank && other.name != p.name:
		return portName{rank: p.rank}
	default:
		return p
	}
}

func (iface *DiscoveredInterface) portName() portName {
	name := strings.TrimSpace(iface.IfName)
	if iface.nameRank != 0 {
		return portName{name, iface.nameRank}
	}
	if name != "" {
		return portName{name, portNative}
	}
	if descr := strings.TrimSpace(iface.IfDescr); descr != "" {
		return portName{descr, portDescription}
	}
	if iface.IfIndex <= 0 {
		return portName{}
	}
	return portName{fmt.Sprintf("Interface-%d", iface.IfIndex), portIndex}
}

func (iface *DiscoveredInterface) setPortName(p portName) {
	iface.IfName, iface.nameRank = p.name, p.rank
}

// Record ambiguity instead of letting the last observation choose a value.
func recordUnique(index map[string]string, key, value string) {
	if key == "" || value == "" {
		return
	}
	if previous, seen := index[key]; seen && previous != value {
		index[key] = ""
		return
	}
	index[key] = value
}

// Resolve all unnamed endpoints from the same inventory snapshot. An ifIndex
// belongs to a device. A shared IP is insufficient even if the two devices
// happen to use the same name for a port.
type portKey struct {
	owner string
	index int32
}

type portNames struct {
	byID   map[portKey]portName
	byIP   map[portKey]portName
	owners map[string]string
}

func indexPortNames(results *DiscoveryResults) portNames {
	names := portNames{
		byID:   make(map[portKey]portName),
		byIP:   make(map[portKey]portName),
		owners: make(map[string]string),
	}
	for _, device := range results.Devices {
		if device == nil {
			continue
		}
		id := strings.TrimSpace(device.DeviceID)
		recordUnique(names.owners, strings.TrimSpace(device.IP), id)
		for _, ip := range alternateIPsFromMetadata(device.Metadata) {
			recordUnique(names.owners, ip, id)
		}
	}
	for _, row := range results.Interfaces {
		if row == nil {
			continue
		}
		id, ip := strings.TrimSpace(row.DeviceID), strings.TrimSpace(row.DeviceIP)
		recordUnique(names.owners, ip, id)
		if row.IfIndex <= 0 {
			continue
		}
		if id != "" {
			key := portKey{id, row.IfIndex}
			names.byID[key] = names.byID[key].merge(row.portName())
		}
		if ip != "" {
			key := portKey{ip, row.IfIndex}
			names.byIP[key] = names.byIP[key].merge(row.portName())
		}
	}
	return names
}

func (job *DiscoveryJob) portNamesLocked() *portNames {
	if job.portNames == nil {
		names := indexPortNames(job.Results)
		job.portNames = &names
	}
	return job.portNames
}

func (names portNames) lookup(link *TopologyLink) string {
	id, ip := strings.TrimSpace(link.LocalDeviceID), strings.TrimSpace(link.LocalDeviceIP)
	if name, found := names.byID[portKey{id, link.LocalIfIndex}]; found {
		return name.name
	}
	if owner, known := names.owners[ip]; known && (owner == "" || id != "" && owner != id) {
		return ""
	}
	return names.byIP[portKey{ip, link.LocalIfIndex}].name
}
