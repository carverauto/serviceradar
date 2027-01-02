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

package mapper

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

type recordingL2Publisher struct {
	mu          sync.Mutex
	devices     []*DiscoveredDevice
	interfaces  []*DiscoveredInterface
	links       []*TopologyLink
	l2Snapshots []*L2InventorySnapshot
}

func (p *recordingL2Publisher) PublishDevice(_ context.Context, device *DiscoveredDevice) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.devices = append(p.devices, device)
	return nil
}

func (p *recordingL2Publisher) PublishInterface(_ context.Context, iface *DiscoveredInterface) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.interfaces = append(p.interfaces, iface)
	return nil
}

func (p *recordingL2Publisher) PublishTopologyLink(_ context.Context, link *TopologyLink) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.links = append(p.links, link)
	return nil
}

func (p *recordingL2Publisher) PublishL2Inventory(_ context.Context, snapshot *L2InventorySnapshot) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.l2Snapshots = append(p.l2Snapshots, snapshot)
	return nil
}

func (p *recordingL2Publisher) snapshots() []*L2InventorySnapshot {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := make([]*L2InventorySnapshot, len(p.l2Snapshots))
	copy(out, p.l2Snapshots)
	return out
}

func boolPtr(v bool) *bool { return &v }

func TestFetchUniFiNetworksForSiteIntegrationV1PaginationAndParsing(t *testing.T) {
	var requestedOffsets []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, http.MethodGet, r.Method)
		assert.Equal(t, "/integration/v1/sites/site-1/networks", r.URL.Path)
		assert.Equal(t, "test-api-key", r.Header.Get("X-API-Key"))

		offset := r.URL.Query().Get("offset")
		requestedOffsets = append(requestedOffsets, offset)

		w.WriteHeader(http.StatusOK)
		switch offset {
		case "0":
			page := make([]map[string]any, 0, uniFiAPIPageLimit)
			page = append(page,
				map[string]any{"id": "net-default", "name": "Default LAN", "vlanId": 0, "enabled": true, "default": true},
				map[string]any{"id": "net-10", "name": "Corp", "vlan_id": 10, "enabled": true},
				map[string]any{"id": "net-20", "name": "Guest", "vlanId": 20, "enabled": false},
			)
			for i := len(page); i < uniFiAPIPageLimit; i++ {
				page = append(page, map[string]any{
					"id":     fmt.Sprintf("net-bulk-%d", i),
					"name":   fmt.Sprintf("VLAN %d", i+100),
					"vlanId": (i % 3000) + 100,
				})
			}
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{"data": page}))
		case fmt.Sprint(uniFiAPIPageLimit):
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"data": []map[string]any{
					{"id": "net-30", "name": "IoT", "vlanId": 30, "is_default": false},
				},
			}))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	apiConfig := UniFiAPIConfig{
		Name:    "Test Controller",
		BaseURL: server.URL + "/integration/v1",
		APIKey:  "test-api-key",
	}
	site := UniFiSite{ID: "site-1", InternalReference: "default", Name: "Lab"}

	networks, err := engine.fetchUniFiNetworksForSite(
		context.Background(),
		server.Client(),
		map[string]string{"X-API-Key": "test-api-key"},
		apiConfig,
		site,
	)
	require.NoError(t, err)
	assert.Equal(t, []string{"0", fmt.Sprint(uniFiAPIPageLimit)}, requestedOffsets)
	require.Len(t, networks, uniFiAPIPageLimit+1)

	vlanID, ok := networks[0].resolvedVLANID()
	assert.True(t, ok)
	assert.Equal(t, int32(1), vlanID)
	assert.True(t, networks[0].isEnabled())
	assert.True(t, networks[0].isDefault())

	vlanID10, ok := networks[1].resolvedVLANID()
	assert.True(t, ok)
	assert.Equal(t, int32(10), vlanID10)

	assert.False(t, networks[2].isEnabled())

	vlanID30, ok := networks[len(networks)-1].resolvedVLANID()
	assert.True(t, ok)
	assert.Equal(t, int32(30), vlanID30)
	assert.True(t, networks[len(networks)-1].isEnabled())
}

func TestFetchUniFiNetworksForSiteFallsBackToLegacyNetworkConf(t *testing.T) {
	v1Hit := false
	legacyHit := false
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/integration/v1/sites/site-1/networks":
			v1Hit = true
			http.NotFound(w, r)
		case "/api/s/default/rest/networkconf":
			legacyHit = true
			assert.Equal(t, "test-api-key", r.Header.Get("X-API-Key"))
			w.WriteHeader(http.StatusOK)
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"meta": map[string]any{"rc": "ok"},
				"data": []map[string]any{
					{"_id": "conf-default", "name": "Default", "purpose": "corporate", "vlan_enabled": false, "enabled": true, "attr_no_delete": true},
					{"_id": "conf-10", "name": "Servers", "purpose": "corporate", "vlan": 10, "vlan_enabled": true, "enabled": true},
					{"_id": "conf-20", "name": "Legacy Disabled", "purpose": "vlan-only", "vlan": 20, "vlan_enabled": true, "enabled": false},
					{"_id": "conf-wan", "name": "WAN1", "purpose": "wan", "enabled": true},
					{"_id": "conf-vpn", "name": "Remote VPN", "purpose": "remote-user-vpn", "enabled": true},
				},
			}))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	apiConfig := UniFiAPIConfig{
		Name:    "Test Controller",
		BaseURL: server.URL + "/integration/v1",
		APIKey:  "test-api-key",
	}
	site := UniFiSite{ID: "site-1", InternalReference: "default", Name: "Lab"}

	networks, err := engine.fetchUniFiNetworksForSite(
		context.Background(),
		server.Client(),
		map[string]string{"X-API-Key": "test-api-key"},
		apiConfig,
		site,
	)
	require.NoError(t, err)
	assert.True(t, v1Hit)
	assert.True(t, legacyHit)

	entries := buildUniFiVLANEntries(networks, nil)
	assert.Equal(t, []VLANEntry{
		{VLANID: 1, Name: "Default", Status: "active", TaggedPorts: []string{}, UntaggedPorts: []string{}},
		{VLANID: 10, Name: "Servers", Status: "active", TaggedPorts: []string{}, UntaggedPorts: []string{}},
		{VLANID: 20, Name: "Legacy Disabled", Status: "disabled", TaggedPorts: []string{}, UntaggedPorts: []string{}},
	}, entries)
}

func TestBuildUniFiVLANEntriesMapsTaggedAndUntaggedPorts(t *testing.T) {
	networks := []UniFiNetwork{
		{ID: "net-default", Name: "Default", VLANID: 0, Default: boolPtr(true), Enabled: boolPtr(true)},
		{ID: "net-10", Name: "Corp", VLANID: 10, Enabled: boolPtr(true)},
		{ID: "net-20", Name: "Guest", VLANID: 20, Enabled: boolPtr(true)},
		{ID: "net-30", Name: "Camera", VLANID: 30, Enabled: boolPtr(false)},
		{ID: "net-invalid", Name: "Invalid", VLANID: 0, Enabled: boolPtr(true)},
	}

	details := &UniFiDeviceDetails{
		PortTable: []UniFiPortEntry{
			{
				PortIdx:                1,
				Name:                   "Uplink",
				NativeNetworkConfID:    "net-default",
				TaggedVLANMgmt:         "auto",
				ExcludedNetworkConfIDs: []string{"net-30"},
			},
			{
				PortIdx:             2,
				Name:                "",
				NativeNetworkConfID: "net-10",
				TaggedVLANMgmt:      "block_all",
			},
			{
				PortIdx:              3,
				Name:                 "AP-Port",
				NativeNetworkConfID:  "net-default",
				TaggedVLANMgmt:       "custom",
				TaggedNetworkConfIDs: []string{"net-10", "net-20"},
			},
			{
				// Duplicate port name should be deduplicated and sorted cleanly.
				PortIdx:             4,
				Name:                "Port 2",
				NativeNetworkConfID: "net-10",
			},
		},
	}

	entries := buildUniFiVLANEntries(networks, details)
	assert.Equal(t, []VLANEntry{
		{
			VLANID:        1,
			Name:          "Default",
			Status:        "active",
			TaggedPorts:   []string{},
			UntaggedPorts: []string{"AP-Port", "Uplink"},
		},
		{
			VLANID:        10,
			Name:          "Corp",
			Status:        "active",
			TaggedPorts:   []string{"AP-Port", "Uplink"},
			UntaggedPorts: []string{"Port 2"},
		},
		{
			VLANID:        20,
			Name:          "Guest",
			Status:        "active",
			TaggedPorts:   []string{"AP-Port", "Uplink"},
			UntaggedPorts: []string{},
		},
		{
			VLANID:        30,
			Name:          "Camera",
			Status:        "disabled",
			TaggedPorts:   []string{},
			UntaggedPorts: []string{},
		},
	}, entries)
}

func TestDiscoveryEnginePublishesUniFiVLANSnapshotWithoutClobberingOtherL2Tables(t *testing.T) {
	switchMAC := "02:00:5e:10:00:01"
	apMAC := "02:00:5e:10:00:02"
	switchID := GenerateDeviceID(switchMAC)

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/integration/v1/sites":
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"data": []UniFiSite{{ID: "site-1", InternalReference: "default", Name: "Lab"}},
			}))
		case "/integration/v1/sites/site-1/devices":
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"data": []map[string]any{
					{
						"id":         "dev-sw",
						"ipAddress":  "192.0.2.10",
						"name":       "Lab-Switch",
						"macAddress": switchMAC,
						"features":   []string{"switching"},
					},
					{
						"id":         "dev-ap",
						"ipAddress":  "192.0.2.20",
						"name":       "Lab-AP",
						"macAddress": apMAC,
						"features":   []string{"accessPoint"},
					},
				},
			}))
		case "/integration/v1/sites/site-1/clients":
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{"data": []any{}}))
		case "/integration/v1/sites/site-1/networks":
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"data": []map[string]any{
					{"id": "net-default", "name": "Default", "default": true, "enabled": true},
					{"id": "net-50", "name": "Management", "vlanId": 50, "enabled": true},
				},
			}))
		case "/integration/v1/sites/site-1/devices/dev-sw":
			// Integration v1 detail payload with interfaces.ports lacking VLAN fields.
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"interfaces": map[string]any{
					"ports": []map[string]any{{"idx": 1, "state": "UP"}},
				},
			}))
		case "/integration/v1/sites/site-1/devices/dev-ap":
			require.NoError(t, json.NewEncoder(w).Encode(map[string]any{
				"interfaces": map[string]any{
					"ports": []map[string]any{{"idx": 1, "state": "UP"}},
				},
			}))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	pub := &recordingL2Publisher{}
	engine := &DiscoveryEngine{
		config: &Config{
			Timeout: 10 * time.Second,
			UniFiAPIs: []UniFiAPIConfig{{
				Name:    "Test Controller",
				BaseURL: server.URL + "/integration/v1",
				APIKey:  "test-api-key",
			}},
		},
		publisher: pub,
		logger:    logger.NewTestLogger(),
	}

	job := &DiscoveryJob{
		ID:  "unifi-vlan-job",
		ctx: context.Background(),
		Params: &DiscoveryParams{
			Seeds: []string{"192.0.2.10"},
			Type:  DiscoveryTypeFull,
			Mode:  "api_only",
		},
		Status: &DiscoveryStatus{
			DiscoveryID: "unifi-vlan-job",
			Status:      DiscoveryStatusRunning,
		},
		Results: &DiscoveryResults{
			DiscoveryID: "unifi-vlan-job",
			Devices:     []*DiscoveredDevice{},
			Interfaces:  []*DiscoveredInterface{},
			Contract: DiscoveryContract{
				ParseDiagnostics: DiscoveryParseDiagnostics{
					ParseFailures:     make(map[string]int),
					UnknownTopLevel:   make(map[string]int),
					ParserMismatches:  make(map[string]int),
					LastFailureByType: make(map[string]string),
				},
			},
		},
		deviceMap: make(map[string]*DeviceInterfaceMap),
	}

	engine.runDiscoveryJob(context.Background(), job)

	snaps := pub.snapshots()
	require.Len(t, snaps, 1, "only the switch/gateway device should receive VLAN snapshots, not the AP")

	snap := snaps[0]
	assert.Equal(t, switchID, snap.DeviceUID)
	assert.Equal(t, "192.0.2.10", snap.TargetIP)
	assert.Positive(t, snap.Generation)
	assert.False(t, snap.Complete, "UniFi VLAN-only snapshots must set Complete=false so SNMP L2 tables are never pruned")
	assert.Empty(t, snap.CompletedTables)
	assert.Empty(t, snap.STPPorts)
	assert.Empty(t, snap.ARPEntries)
	assert.Empty(t, snap.FDBEntries)
	assert.Empty(t, snap.LAGMembers)
	assert.Equal(t, []VLANEntry{
		{VLANID: 1, Name: "Default", Status: "active", TaggedPorts: []string{}, UntaggedPorts: []string{}},
		{VLANID: 50, Name: "Management", Status: "active", TaggedPorts: []string{}, UntaggedPorts: []string{}},
	}, snap.VLANs)

	raw, err := json.Marshal(snap)
	require.NoError(t, err)
	assert.NotContains(t, string(raw), "unique_mac_count", "omitting unique_mac_count preserves SNMP MAC counts on upsert")
}
