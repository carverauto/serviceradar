package mapper

import "testing"

func TestRecursiveSNMPTargetsEnabledDefaultsFalse(t *testing.T) {
	if !recursiveSNMPTargetsEnabled(nil) {
		t.Fatal("expected nil job to enable recursive SNMP targets by default")
	}

	job := &DiscoveryJob{
		Params: &DiscoveryParams{},
	}

	if !recursiveSNMPTargetsEnabled(job) {
		t.Fatal("expected recursive SNMP targets to default enabled")
	}
}

func TestRecursiveSNMPTargetsEnabledHonorsJobOption(t *testing.T) {
	job := &DiscoveryJob{
		Params: &DiscoveryParams{
			Options: map[string]string{
				"recursive_snmp_targets_enabled": "true",
			},
		},
	}

	if !recursiveSNMPTargetsEnabled(job) {
		t.Fatal("expected recursive SNMP targets to enable from job option")
	}
}

func TestRecursiveSNMPTargetsEnabledHonorsFalseJobOption(t *testing.T) {
	job := &DiscoveryJob{
		Params: &DiscoveryParams{
			Options: map[string]string{
				"recursive_snmp_targets_enabled": "false",
			},
		},
	}

	if recursiveSNMPTargetsEnabled(job) {
		t.Fatal("expected recursive SNMP targets to disable from job option")
	}
}

func TestRecursiveTopologyLinkEligibleAcceptsDirectLLDP(t *testing.T) {
	link := &TopologyLink{
		Protocol: "LLDP",
		Metadata: map[string]string{},
	}

	if !recursiveTopologyLinkEligible(link) {
		t.Fatal("expected LLDP direct link to be recursive target eligible")
	}
}

func TestRecursiveTopologyLinkEligibleAcceptsSNMPARPCandidateOnlyWithNeighborIP(t *testing.T) {
	link := &TopologyLink{
		Protocol:         "SNMP-L2",
		NeighborMgmtAddr: "192.168.10.154",
		Metadata: map[string]string{
			"candidate_only":    "true",
			"source":            "snmp-arp-only",
			"confidence_reason": "single_identifier_inference",
		},
	}

	if !recursiveTopologyLinkEligible(link) {
		t.Fatal("expected SNMP ARP candidate_only link with neighbor IP to seed recursion")
	}
}

func TestRecursiveTopologyLinkEligibleRejectsCandidateOnlyWithoutNeighborIP(t *testing.T) {
	link := &TopologyLink{
		Protocol: "SNMP-L2",
		Metadata: map[string]string{
			"candidate_only":    "true",
			"source":            "snmp-arp-only",
			"confidence_reason": "single_identifier_inference",
		},
	}

	if recursiveTopologyLinkEligible(link) {
		t.Fatal("expected candidate_only link without neighbor IP to stay ineligible for recursion")
	}
}

func TestRecursiveTopologyLinkEligibleRejectsEndpointAttachment(t *testing.T) {
	link := &TopologyLink{
		Protocol: "UniFi-API",
		Metadata: map[string]string{
			"evidence_class":  "inferred-segment",
			"relation_family": "ATTACHED_TO",
		},
	}

	if recursiveTopologyLinkEligible(link) {
		t.Fatal("expected endpoint attachment link to be ineligible for recursion")
	}
}

func TestRecursiveTopologyLinkEligibleAcceptsUniFiWiredClientWithMgmtIP(t *testing.T) {
	link := &TopologyLink{
		Protocol:         "UniFi-API",
		NeighborMgmtAddr: "192.168.2.55",
		Metadata: map[string]string{
			"source":            "unifi-api-wired-client",
			"evidence_class":    "endpoint-attachment",
			"confidence_reason": "controller_wired_client_switch_level",
		},
	}

	if !recursiveTopologyLinkEligible(link) {
		t.Fatal("expected UniFi wired client with a management IP to seed recursive SNMP")
	}
}

func TestRecursiveTopologyLinkEligibleRejectsWirelessClient(t *testing.T) {
	link := &TopologyLink{
		Protocol:         "UniFi-API",
		NeighborMgmtAddr: "192.168.1.50",
		Metadata: map[string]string{
			"source":         "unifi-api-wireless-client",
			"evidence_class": "endpoint-attachment",
		},
	}

	if recursiveTopologyLinkEligible(link) {
		t.Fatal("expected wireless client associations to stay out of recursive SNMP")
	}
}

func TestCollectRecursiveSNMPTargetsIncludesLLDPMgmtAddr(t *testing.T) {
	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			TopologyLinks: []*TopologyLink{
				{
					Protocol:         "LLDP",
					NeighborMgmtAddr: "10.99.0.12",
					Metadata:         map[string]string{"source": "lldp"},
				},
				{
					Protocol:         "LLDP",
					NeighborMgmtAddr: "10.99.0.21",
					Metadata:         map[string]string{"source": "lldp"},
				},
			},
		},
	}

	targets := engine.collectRecursiveSNMPTargets(job, map[string]bool{"10.99.0.11": true})
	if !targets["10.99.0.12"] || !targets["10.99.0.21"] {
		t.Fatalf("expected recursive CORE/EDGE loopbacks, got %#v", targets)
	}
	if targets["10.99.0.11"] {
		t.Fatalf("did not expect the seed IP to be re-queued: %#v", targets)
	}
}

func TestCollectRecursiveSNMPTargetsIncludesUniFiWiredClient(t *testing.T) {
	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			TopologyLinks: []*TopologyLink{
				{
					Protocol:         "UniFi-API",
					NeighborMgmtAddr: "192.168.2.55",
					Metadata: map[string]string{
						"source":         "unifi-api-wired-client",
						"evidence_class": "endpoint-attachment",
					},
				},
			},
		},
	}

	targets := engine.collectRecursiveSNMPTargets(job, map[string]bool{"192.168.1.1": true})
	if !targets["192.168.2.55"] {
		t.Fatalf("expected recursive target 192.168.2.55, got %#v", targets)
	}
}

func TestRecursiveTopologyLinkEligibleRejectsWeakInference(t *testing.T) {
	link := &TopologyLink{
		Protocol: "SNMP-L2",
		Metadata: map[string]string{
			"source":            "snmp-arp-fdb",
			"confidence_reason": "single_identifier_inference",
			"evidence_class":    "inferred-segment",
			"relation_family":   "OBSERVED_TO",
		},
	}

	if recursiveTopologyLinkEligible(link) {
		t.Fatal("expected weak inference link to be ineligible for recursion")
	}
}

func TestCollectRecursiveSNMPTargetsUsesNeighborMgmtAddr(t *testing.T) {
	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			TopologyLinks: []*TopologyLink{
				{
					Protocol:         "LLDP",
					Metadata:         map[string]string{},
					NeighborMgmtAddr: "192.168.10.10",
				},
			},
		},
	}

	targets := engine.collectRecursiveSNMPTargets(job, map[string]bool{})
	if !targets["192.168.10.10"] {
		t.Fatalf("expected recursive target 192.168.10.10, got %#v", targets)
	}
}

func TestCollectRecursiveSNMPTargetsResolvesNeighborIdentityToKnownDeviceIP(t *testing.T) {
	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			Devices: []*DiscoveredDevice{
				{
					IP:       "192.168.1.233",
					MAC:      "d0:21:f9:b4:32:79",
					Hostname: "uap-nanohd.local",
				},
			},
			TopologyLinks: []*TopologyLink{
				{
					Protocol:           "LLDP",
					Metadata:           map[string]string{},
					NeighborChassisID:  "d0:21:f9:b4:32:79",
					NeighborSystemName: "UAP-nanoHD",
				},
			},
		},
	}

	targets := engine.collectRecursiveSNMPTargets(job, map[string]bool{})
	if !targets["192.168.1.233"] {
		t.Fatalf("expected recursive target resolved from identity, got %#v", targets)
	}
}

func TestCollectRecursiveSNMPTargetsSkipsKnownTargets(t *testing.T) {
	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			Devices: []*DiscoveredDevice{
				{
					IP:       "192.168.1.233",
					MAC:      "d0:21:f9:b4:32:79",
					Hostname: "uap-nanohd",
				},
			},
			TopologyLinks: []*TopologyLink{
				{
					Protocol:           "LLDP",
					Metadata:           map[string]string{},
					NeighborSystemName: "uap-nanohd",
				},
			},
		},
	}

	targets := engine.collectRecursiveSNMPTargets(job, map[string]bool{"192.168.1.233": true})
	if len(targets) != 0 {
		t.Fatalf("expected no new targets, got %#v", targets)
	}
}

func TestCollectRecursiveSNMPTargetsKeepsOnlyExplicitAddressWithConflictingInventory(t *testing.T) {
	const (
		seed     = "192.0.2.10"
		first    = "192.0.2.20"
		second   = "192.0.2.30"
		explicit = "192.0.2.40"
		chassis  = "02:00:00:00:00:20"
		deviceID = "switch-20"
	)
	left := &DiscoveredDevice{IP: first, Hostname: "relay.east.example.com", MAC: chassis, DeviceID: deviceID}
	right := &DiscoveredDevice{IP: second, Hostname: "relay.west.example.com", MAC: chassis, DeviceID: deviceID}
	job := &DiscoveryJob{Results: &DiscoveryResults{
		TopologyLinks: []*TopologyLink{
			{Protocol: "LLDP", NeighborSystemName: "relay"},
			{Protocol: "LLDP", NeighborChassisID: chassis},
			{Protocol: "LLDP", Metadata: map[string]string{"neighbor_device_id": deviceID}},
			{
				Protocol:           "LLDP",
				NeighborSystemName: "relay",
				NeighborChassisID:  chassis,
				NeighborMgmtAddr:   explicit,
				Metadata:           map[string]string{"neighbor_device_id": deviceID},
			},
		},
	}}

	engine := &DiscoveryEngine{}
	// Only the seed has been polled. Returning either inventory IP would
	// schedule a walk, so the known-target filter cannot hide a bad guess.
	knownTargets := map[string]bool{seed: true}
	for _, devices := range [][]*DiscoveredDevice{{left, right, left}, {right, left, right}} {
		job.Results.Devices = devices
		targets := engine.collectRecursiveSNMPTargets(job, knownTargets)
		if len(targets) != 1 || !targets[explicit] {
			t.Fatalf("inventory starting with %s yielded %v, want only %s", devices[0].IP, targets, explicit)
		}
	}
}

func TestCollectRecursiveSNMPTargetsSkipsWeakInferredLinks(t *testing.T) {
	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			TopologyLinks: []*TopologyLink{
				{
					Protocol:         "SNMP-L2",
					NeighborMgmtAddr: "192.168.10.10",
					Metadata: map[string]string{
						"source":            "snmp-arp-fdb",
						"confidence_reason": "single_identifier_inference",
						"evidence_class":    "inferred-segment",
						"relation_family":   "OBSERVED_TO",
					},
				},
			},
		},
	}

	targets := engine.collectRecursiveSNMPTargets(job, map[string]bool{})
	if len(targets) != 0 {
		t.Fatalf("expected no recursive targets from weak inferred link, got %#v", targets)
	}
}
