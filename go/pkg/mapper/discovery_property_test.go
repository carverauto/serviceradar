package mapper

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"testing"

	"github.com/stretchr/testify/require"
	"pgregory.net/rapid"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

func TestMapperEvidence(t *testing.T) {
	t.Run("owner", rapid.MakeCheck(checkMapperOwner))
	t.Run("replay", rapid.MakeCheck(checkMapperReplay))
	t.Run("aliases", rapid.MakeCheck(checkMapperAliases))
	t.Run("claims", rapid.MakeCheck(checkMapperDeviceClaims))
}

func FuzzMapperEvidence(f *testing.F) {
	for _, b := range []byte{0, 1, 2} {
		seed := make([]byte, 512)
		for i := 0; i < 128; i += 8 {
			seed[i] = b
		}
		f.Add(seed)
	}
	f.Fuzz(rapid.MakeFuzz(func(t *rapid.T) {
		checkMapperOwner(t)
		checkMapperReplay(t)
		checkMapperAliases(t)
		checkMapperDeviceClaims(t)
	}))
}

func checkMapperOwner(t *rapid.T) {
	index := rapid.Int32Range(1, 65534).Draw(t, "index")
	label := fmt.Sprintf("jack-%d", index)
	const addr = "192.0.2.62"
	rows := []*DiscoveredInterface{
		{DeviceID: "left", DeviceIP: addr, IfIndex: index, IfName: label},
		{DeviceID: "right", DeviceIP: addr, IfIndex: index, IfName: label},
		{DeviceIP: addr, IfIndex: index, IfName: "fallback"},
		{DeviceID: "left", DeviceIP: addr, IfIndex: index + 1, IfName: "adjacent"},
	}
	job := &DiscoveryJob{Results: &DiscoveryResults{Interfaces: rapid.Permutation(rows).Draw(t, "interfaces")}}
	for _, tc := range []struct{ owner, name, want string }{
		{"left", "", label}, {"", "", ""}, {"other", "", ""}, {"right", "provided", "provided"},
	} {
		link := &TopologyLink{LocalDeviceID: tc.owner, LocalDeviceIP: addr, LocalIfIndex: index, LocalIfName: tc.name}
		resolveLocalInterfaceName(job, link)
		if link.LocalIfName != tc.want {
			t.Fatalf("owner %q resolved %q, want %q", tc.owner, link.LocalIfName, tc.want)
		}
	}
}

// Build each update afresh. The real merge path modifies an existing row in place.
func checkMapperReplay(t *rapid.T) {
	index := rapid.Int32Range(1, 65534).Draw(t, "index")
	label := fmt.Sprintf("line-%d", index)
	want := label
	updates := []string{"controller", "description", "native", "native", "empty"}
	if rapid.Bool().Draw(t, "conflict") {
		updates = append(updates, "different")
		want = ""
	}
	updates = rapid.Permutation(updates).Draw(t, "updates")
	for range 2 {
		e := &DiscoveryEngine{}
		job := &DiscoveryJob{ID: "replay", Results: &DiscoveryResults{}}
		for i, update := range updates {
			if i == 1 {
				link := &TopologyLink{LocalDeviceID: "unit", LocalIfIndex: index}
				e.publishTopologyLinks(job, []*TopologyLink{link}, "", "LLDP")
			}
			row := &DiscoveredInterface{DeviceID: "unit", IfIndex: index, Metadata: map[string]string{}}
			switch update {
			case "native":
				row.IfName = label
			case "different":
				row.IfName = "competing"
			case "description":
				row.IfDescr = "description"
			case "controller":
				var ports UniFiInterfaces
				if err := json.Unmarshal([]byte(fmt.Sprintf(`{"ports":[{"idx":%d}]}`, index)), &ports); err != nil {
					t.Fatal(err)
				}
				rows := e.processSwitchInterfaces(job, &UniFiDevice{}, "unit", ports, UniFiAPIConfig{}, UniFiSite{})
				if len(rows) != 1 {
					t.Fatalf("controller returned %d rows", len(rows))
				}
				e.upsertInterface(job, rows[0])
				continue
			}
			e.finalizeInterfaces(job, map[int]*DiscoveredInterface{int(index): row}, job.ID)
			e.upsertInterface(job, row)
		}
		e.reconcileIdentity(job)
		link := job.Results.TopologyLinks[0]
		if len(job.Results.Interfaces) != 1 || link.LocalIfName != want || job.Results.Interfaces[0].IfName != want {
			t.Fatalf("updates %v produced %d port(s), link label %q, want one port with label %q", updates, len(job.Results.Interfaces), link.LocalIfName, want)
		}
		slices.Reverse(updates)
	}
}

func checkMapperAliases(t *rapid.T) {
	const first, second, mac = "192.0.2.164", "198.51.100.71", "02:6b:17:20:a1:33"
	left := &DiscoveredDevice{IP: first, Hostname: "relay.east.example.test", DeviceID: "unit.a", MAC: mac}
	right := &DiscoveredDevice{IP: second, SysName: "relay.west.example.test", DeviceID: "unit.b", MAC: mac}
	devices := rapid.Permutation([]*DiscoveredDevice{left, left, right}).Draw(t, "devices")
	e := &DiscoveryEngine{}
	for _, tc := range []struct{ name, chassis, id, explicit, want string }{
		{"relay", "", "", "", ""},
		{"", mac, "", "", ""},
		{" RELAY.east.example.test ", "", "", "", first},
		{"relay", "", "unit.b", "", second},
		{"relay", mac, "", first, first},
		{"relay.west.example.test", "", "", first, first},
	} {
		link := &TopologyLink{Protocol: "LLDP", NeighborMgmtAddr: tc.explicit, NeighborChassisID: tc.chassis,
			NeighborSystemName: tc.name, Metadata: map[string]string{"neighbor_device_id": tc.id}}
		job := &DiscoveryJob{Results: &DiscoveryResults{Devices: devices, TopologyLinks: []*TopologyLink{link}}}
		want := map[string]bool{}
		if tc.want != "" {
			want[tc.want] = true
		}
		got := e.collectRecursiveSNMPTargets(job, nil)
		if !maps.Equal(got, want) {
			t.Fatalf("hints %+v yielded %v, want %v", tc, got, want)
		}
		if again := e.collectRecursiveSNMPTargets(job, got); len(again) != 0 {
			t.Fatalf("retried known targets %v", again)
		}
	}
}

func TestMapperObservationMatchesPublishedLink(t *testing.T) {
	publisher := &recordingPublisher{}
	e := &DiscoveryEngine{publisher: publisher}
	job := &DiscoveryJob{ID: "round-example", ctx: context.Background(), Results: &DiscoveryResults{
		Interfaces: []*DiscoveredInterface{{DeviceID: "alpha", IfIndex: 37, IfName: "channel"}},
	}}
	link := &TopologyLink{Protocol: "LLDP", LocalDeviceID: "alpha", LocalIfIndex: 37,
		Metadata: map[string]string{"neighbor_device_id": "beta", "neighbor_ip": "203.0.113.194"}}
	e.publishTopologyLinks(job, []*TopologyLink{link}, "", "LLDP")
	if len(publisher.topologyLinks) != 1 || len(job.Results.TopologyLinks) != 1 {
		t.Fatal("expected one stored and published link")
	}
	published := publisher.topologyLinks[0]
	var wire TopologyObservationV2
	if err := json.Unmarshal([]byte(published.Metadata["observation_v2_json"]), &wire); err != nil {
		t.Fatal(err)
	}
	for _, obs := range []*TopologyObservationV2{published.Observation, &wire} {
		if obs == nil || obs.DiscoveryID != job.ID || obs.SourceEndpoint.IfName != "channel" ||
			obs.SourceEndpoint.IfIndex != 37 || obs.SourceEndpoint.DeviceID != "alpha" ||
			obs.TargetEndpoint.DeviceID != "beta" || obs.TargetEndpoint.IP != "203.0.113.194" {
			t.Fatalf("inconsistent observation %+v", obs)
		}
	}
}

func TestMapperPortOwnerAfterGrouping(t *testing.T) {
	const addr = "203.0.113.211"
	job := &DiscoveryJob{Results: &DiscoveryResults{Interfaces: []*DiscoveredInterface{
		{DeviceID: "unit-b", DeviceIP: addr}, {DeviceIP: addr}, {DeviceID: "other", DeviceIP: addr},
	}}}
	groups := map[string]*deviceGroup{
		"alpha": {DeviceIDs: map[string]struct{}{"unit-a": {}}, IPs: map[string]struct{}{addr: {}}},
		"beta":  {DeviceIDs: map[string]struct{}{"unit-b": {}}, IPs: map[string]struct{}{addr: {}}},
	}
	(&DiscoveryEngine{}).updateInterfaceDeviceIDs(job, groups)
	for i, want := range []string{"beta", "", "other"} {
		if got := job.Results.Interfaces[i].DeviceID; got != want {
			t.Errorf("row %d owner %q, want %q", i, got, want)
		}
	}
}

func checkMapperDeviceClaims(t *rapid.T) {
	const addr = "203.0.113.97"
	a := &DiscoveredDevice{DeviceID: "alpha", IP: addr, MAC: "02:ab:6c:00:15:01"}
	b := &DiscoveredDevice{DeviceID: "beta", IP: addr, MAC: "02:ab:6c:00:15:02"}
	alias := &DiscoveredDevice{DeviceID: "proxy", IP: "192.0.2.111", Metadata: map[string]string{"alt_ip:" + addr: "1"}}
	devices := rapid.Permutation([]*DiscoveredDevice{a, b, a, alias}).Draw(t, "claimants")
	job := &DiscoveryJob{Results: &DiscoveryResults{
		Devices: devices, Interfaces: []*DiscoveredInterface{{DeviceID: a.DeviceID, DeviceIP: addr, IfIndex: 73, IfName: "native"}},
	}}
	e := &DiscoveryEngine{}
	if id, mac := e.resolveExistingDeviceIdentityByIP(job, addr); id != "" || mac != "" {
		t.Fatalf("ambiguous address selected %q %q", id, mac)
	}
	link := &TopologyLink{LocalDeviceIP: addr, LocalIfIndex: 73}
	resolveLocalInterfaceName(job, link)
	if link.LocalIfName != "" {
		t.Fatalf("ambiguous device inherited port %q", link.LocalIfName)
	}
	links := map[string]*TopologyLink{}
	e.ensureCDPLinkExists(links, "example", "73", addr, job)
	if links["example"].LocalDeviceID != "" {
		t.Fatalf("CDP selected an arbitrary owner: %q", links["example"].LocalDeviceID)
	}
	job.Results.Devices = []*DiscoveredDevice{alias, alias}
	if id := e.lookupLocalDeviceID(job, addr); id != alias.DeviceID {
		t.Fatalf("unique alternate owner %q, want %q", id, alias.DeviceID)
	}

	groups := map[string]*deviceGroup{
		a.DeviceID: {MACs: map[string]struct{}{a.MAC: {}}, IPs: map[string]struct{}{addr: {}}},
		b.DeviceID: {MACs: map[string]struct{}{b.MAC: {}}, IPs: map[string]struct{}{addr: {}}},
	}
	claim := &DeviceInterfaceMap{IPs: map[string]struct{}{addr: {}}}
	if id := e.findMatchingGroup(groups, claim); id != "" {
		t.Fatalf("address-only claim merged with %q", id)
	}
	claim.MACs = map[string]struct{}{b.MAC: {}}
	if id := e.findMatchingGroup(groups, claim); id != b.DeviceID {
		t.Fatalf("MAC match picked %q", id)
	}
}

func TestMapperInventoryChangesInvalidateResolution(t *testing.T) {
	e := &DiscoveryEngine{}
	job := &DiscoveryJob{Results: &DiscoveryResults{}}
	for i, tc := range []struct{ label, want string }{{"first", "first"}, {"second", ""}, {"first", ""}} {
		e.upsertInterface(job, &DiscoveredInterface{DeviceID: "x", IfIndex: 61, IfName: tc.label})
		link := &TopologyLink{LocalDeviceID: "x", LocalIfIndex: 61}
		resolveLocalInterfaceName(job, link)
		if link.LocalIfName != tc.want {
			t.Fatalf("update %d got %q, want %q", i, link.LocalIfName, tc.want)
		}
	}
}

func TestMapperEvidenceRecursivePortConflict(t *testing.T) {
	const seed, next = "192.0.2.18", "192.0.2.19"
	for _, names := range [][2]string{{"eth0", "Gi0/5"}, {"Gi0/5", "eth0"}} {
		t.Run(names[0], func(t *testing.T) {
			publisher := &recordingPublisher{}
			e := &DiscoveryEngine{publisher: publisher, logger: logger.NewTestLogger()}
			job := &DiscoveryJob{
				ID: "recursive", ctx: t.Context(), Params: &DiscoveryParams{Type: DiscoveryTypeFull},
				Status: &DiscoveryStatus{Status: DiscoveryStatusRunning}, Results: &DiscoveryResults{},
				deviceMap: make(map[string]*DeviceInterfaceMap),
			}
			enrich := func(ip, name string) string {
				device := e.initializeDevice(ip)
				device.MAC = "02:19:23:45:67:89"
				e.generateDeviceID(job, device, ip)
				e.addOrUpdateDeviceToResults(job, device)
				e.upsertInterface(job, &DiscoveredInterface{DeviceID: device.DeviceID, DeviceIP: ip, IfIndex: 5, IfName: name})
				return device.DeviceID
			}
			id := enrich(seed, names[0])
			e.reconcileIdentity(job)
			link := TopologyLink{Protocol: "LLDP", LocalDeviceID: id, LocalDeviceIP: seed, LocalIfIndex: 5, NeighborMgmtAddr: next}
			explicit, candidate := link, link
			explicit.LocalIfName = names[0]
			candidate.Metadata = map[string]string{"candidate_only": "true"}
			e.publishTopologyLinks(job, []*TopologyLink{&link, &explicit, &candidate}, seed, "LLDP")
			require.True(t, recursiveSNMPTargetsEnabled(job))
			targets := e.collectRecursiveSNMPTargets(job, map[string]bool{seed: true})
			require.Equal(t, map[string]bool{next: true}, targets)
			for ip := range targets {
				require.Equal(t, id, enrich(ip, names[1]))
			}
			e.finalizeJobStatus(job)
			require.Equal(t, DiscoveryStatusCompleted, job.Status.Status)
			require.Len(t, job.Results.Interfaces, 1)
			require.Empty(t, job.Results.Interfaces[0].IfName)
			require.Len(t, publisher.topologyLinks, 2)
			require.Len(t, job.Results.TopologyLinks, 3)
			check := func(got *TopologyLink, want string) {
				t.Helper()
				require.Equal(t, want, got.LocalIfName)
				require.Equal(t, want, got.Observation.SourceEndpoint.IfName)
				require.Equal(t, id, got.Observation.SourceEndpoint.DeviceID)
				require.Equal(t, next, got.Observation.TargetEndpoint.IP)
				var wire TopologyObservationV2
				require.NoError(t, json.Unmarshal([]byte(got.Metadata["observation_v2_json"]), &wire))
				require.Equal(t, *got.Observation, wire)
			}
			check(publisher.topologyLinks[0], names[0])
			check(job.Results.TopologyLinks[0], "")
			check(job.Results.TopologyLinks[1], names[0])
			check(job.Results.TopologyLinks[2], "")
		})
	}
}
