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
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
	"time"
)

const (
	uniFiNetworksMaxPages    = (defaultMaxL2VLANEntries + uniFiAPIPageLimit - 1) / uniFiAPIPageLimit
	uniFiNetworkBodyMaxBytes = 16 << 20
	uniFiMinVLANID           = 1
	uniFiMaxVLANID           = 4094
)

var errUniFiLegacyNetworksRequestFailed = errors.New("legacy UniFi networkconf request failed")

// UniFiNetwork represents a site network/VLAN returned by the UniFi
// Integration v1 /sites/{site}/networks endpoint (or normalized from legacy
// /api/s/{site}/rest/networkconf).
type UniFiNetwork struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	VLANID      int32  `json:"vlanId"`
	VLANIDSnake int32  `json:"vlan_id"`
	Enabled     *bool  `json:"enabled"`
	Default     *bool  `json:"default"`
	IsDefault   *bool  `json:"is_default"`
}

func (n UniFiNetwork) vlanID() int32 {
	if n.VLANID > 0 {
		return n.VLANID
	}
	return n.VLANIDSnake
}

func (n UniFiNetwork) isEnabled() bool {
	if n.Enabled == nil {
		return true
	}
	return *n.Enabled
}

func (n UniFiNetwork) isDefault() bool {
	if n.Default != nil {
		return *n.Default
	}
	if n.IsDefault != nil {
		return *n.IsDefault
	}
	return false
}

func (n UniFiNetwork) resolvedVLANID() (int32, bool) {
	id := n.vlanID()
	if id >= uniFiMinVLANID && id <= uniFiMaxVLANID {
		return id, true
	}
	if id == 0 && n.isDefault() {
		return 1, true
	}
	return 0, false
}

type legacyUniFiNetworkRecord struct {
	ID           string `json:"_id"`
	Name         string `json:"name"`
	VLAN         int32  `json:"vlan"`
	VLANEnabled  *bool  `json:"vlan_enabled"`
	Enabled      *bool  `json:"enabled"`
	Purpose      string `json:"purpose"`
	AttrNoDelete *bool  `json:"attr_no_delete"`
}

func (r legacyUniFiNetworkRecord) isDefaultLAN() bool {
	purpose := strings.ToLower(strings.TrimSpace(r.Purpose))
	if r.VLAN != 0 {
		return false
	}
	if r.AttrNoDelete != nil && *r.AttrNoDelete && (purpose == "" || purpose == "corporate") {
		return true
	}
	return purpose == "corporate" && (r.VLANEnabled == nil || !*r.VLANEnabled)
}

func (r legacyUniFiNetworkRecord) toUniFiNetwork() (UniFiNetwork, bool) {
	purpose := strings.ToLower(strings.TrimSpace(r.Purpose))
	if purpose == "wan" || purpose == "remote-user-vpn" || purpose == "site-vpn" {
		return UniFiNetwork{}, false
	}

	isDefault := r.isDefaultLAN()
	vlanID := r.VLAN
	if vlanID < uniFiMinVLANID || vlanID > uniFiMaxVLANID {
		if !isDefault {
			return UniFiNetwork{}, false
		}
		vlanID = 1
	}

	net := UniFiNetwork{
		ID:      strings.TrimSpace(r.ID),
		Name:    strings.TrimSpace(r.Name),
		VLANID:  vlanID,
		Enabled: r.Enabled,
	}
	if isDefault {
		d := true
		net.Default = &d
	}
	return net, true
}

func isUniFiEndpointUnsupported(err error) bool {
	var statusErr *uniFiHTTPStatusError
	if !errors.As(err, &statusErr) {
		return false
	}
	switch statusErr.statusCode {
	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return true
	default:
		return false
	}
}

func legacyUniFiNetworkConfURL(apiConfig UniFiAPIConfig, site UniFiSite) (string, error) {
	return legacyUniFiSiteURL(apiConfig, site, "rest/networkconf")
}

// fetchUniFiNetworksForSite fetches site networks from Integration v1
// /sites/{site}/networks, falling back to legacy /api/s/{site}/rest/networkconf
// when the v1 endpoint is absent or unsupported.
func (e *DiscoveryEngine) fetchUniFiNetworksForSite(
	ctx context.Context,
	client *http.Client,
	headers map[string]string,
	apiConfig UniFiAPIConfig,
	site UniFiSite,
) ([]UniFiNetwork, error) {
	networksURL := fmt.Sprintf("%s/sites/%s/networks", apiConfig.BaseURL, site.ID)
	networks, err := fetchUniFiPagedDataWithPageCap[UniFiNetwork](
		ctx,
		client,
		headers,
		networksURL,
		"networks",
		apiConfig.Name,
		site.Name,
		uniFiNetworksMaxPages,
	)
	if err == nil {
		if len(networks) > defaultMaxL2VLANEntries {
			networks = networks[:defaultMaxL2VLANEntries]
		}
		return networks, nil
	}

	if !isUniFiEndpointUnsupported(err) {
		return nil, err
	}

	legacyNetworks, legacyErr := e.fetchLegacyUniFiNetworksForSite(ctx, client, headers, apiConfig, site)
	if legacyErr != nil {
		if errors.Is(legacyErr, ErrUniFiLegacyBaseURLInvalid) || errors.Is(legacyErr, ErrUniFiLegacySiteRefMissing) {
			return nil, err
		}
		return nil, legacyErr
	}
	return legacyNetworks, nil
}

func (*DiscoveryEngine) fetchLegacyUniFiNetworksForSite(
	ctx context.Context,
	client *http.Client,
	headers map[string]string,
	apiConfig UniFiAPIConfig,
	site UniFiSite,
) ([]UniFiNetwork, error) {
	legacyURL, err := legacyUniFiNetworkConfURL(apiConfig, site)
	if err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, legacyURL, http.NoBody)
	if err != nil {
		return nil, fmt.Errorf("failed to create legacy networkconf request for site %s: %w", site.Name, err)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}

	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("failed to fetch legacy UniFi networks for site %s: %w", site.Name, err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf(
			"%w: controller %s site %s status %d",
			errUniFiLegacyNetworksRequestFailed,
			apiConfig.Name,
			site.Name,
			resp.StatusCode,
		)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, uniFiNetworkBodyMaxBytes))
	if err != nil {
		return nil, fmt.Errorf("failed to read legacy UniFi networks for site %s: %w", site.Name, err)
	}

	var legacyResp struct {
		Data []legacyUniFiNetworkRecord `json:"data"`
	}
	if err := json.Unmarshal(body, &legacyResp); err != nil {
		return nil, fmt.Errorf("failed to parse legacy UniFi networks for site %s: %w", site.Name, err)
	}

	out := make([]UniFiNetwork, 0, len(legacyResp.Data))
	for i := range legacyResp.Data {
		net, ok := legacyResp.Data[i].toUniFiNetwork()
		if !ok {
			continue
		}
		out = append(out, net)
		if len(out) >= defaultMaxL2VLANEntries {
			break
		}
	}
	return out, nil
}

type uniFiPortVLANInfo struct {
	label          string
	nativeID       string
	taggedVLANMgmt string
	excludedIDs    map[string]struct{}
	taggedIDs      map[string]struct{}
}

func makeIDSet(ids ...[]string) map[string]struct{} {
	var set map[string]struct{}
	for _, list := range ids {
		for _, raw := range list {
			id := strings.TrimSpace(raw)
			if id == "" {
				continue
			}
			if set == nil {
				set = make(map[string]struct{}, len(list))
			}
			set[id] = struct{}{}
		}
	}
	return set
}

func uniFiPortLabel(name, ifName string, idx int32) string {
	if trimmed := strings.TrimSpace(name); trimmed != "" {
		return trimmed
	}
	if trimmed := strings.TrimSpace(ifName); trimmed != "" {
		return trimmed
	}
	if idx > 0 {
		return fmt.Sprintf("Port %d", idx)
	}
	return ""
}

func extractUniFiPortVLANInfos(details *UniFiDeviceDetails) []uniFiPortVLANInfo {
	if details == nil {
		return nil
	}

	portTable := details.normalizedPortTable()
	if len(portTable) > 0 {
		ports := make([]uniFiPortVLANInfo, 0, len(portTable))
		for i := range portTable {
			p := &portTable[i]
			label := uniFiPortLabel(p.Name, p.IfName, p.ifIndex())
			if label == "" {
				continue
			}
			nativeID := firstNonEmpty(
				strings.TrimSpace(p.NativeNetworkConfID),
				strings.TrimSpace(p.NativeNetworkConfIDCamel),
				strings.TrimSpace(p.NativeNetworkID),
				strings.TrimSpace(p.NativeNetworkIDCamel),
			)
			taggedMgmt := strings.ToLower(firstNonEmpty(
				strings.TrimSpace(p.TaggedVLANMgmt),
				strings.TrimSpace(p.TaggedVLANMgmtCamel),
			))
			excluded := makeIDSet(p.ExcludedNetworkConfIDs, p.ExcludedNetworkConfIDsCamel)
			tagged := makeIDSet(p.TaggedNetworkConfIDs, p.TaggedNetworkConfIDsCamel)
			if nativeID == "" && taggedMgmt == "" && len(tagged) == 0 {
				continue
			}
			ports = append(ports, uniFiPortVLANInfo{
				label:          label,
				nativeID:       nativeID,
				taggedVLANMgmt: taggedMgmt,
				excludedIDs:    excluded,
				taggedIDs:      tagged,
			})
		}
		return ports
	}

	if len(details.Interfaces.Ports) == 0 {
		return nil
	}

	ports := make([]uniFiPortVLANInfo, 0, len(details.Interfaces.Ports))
	for i := range details.Interfaces.Ports {
		p := &details.Interfaces.Ports[i]
		label := uniFiPortLabel(p.Name, p.IfName, int32(p.Idx))
		if label == "" {
			continue
		}
		nativeID := firstNonEmpty(
			strings.TrimSpace(p.NativeNetworkID),
			strings.TrimSpace(p.NativeNetworkIDSnake),
			strings.TrimSpace(p.NativeNetworkConfID),
		)
		taggedMgmt := strings.ToLower(firstNonEmpty(
			strings.TrimSpace(p.TaggedVLANMgmt),
			strings.TrimSpace(p.TaggedVLANMgmtSnake),
		))
		excluded := makeIDSet(p.ExcludedNetworkIDs, p.ExcludedNetworkConfIDs)
		tagged := makeIDSet(p.TaggedNetworkIDs, p.TaggedNetworkConfIDs)
		if nativeID == "" && taggedMgmt == "" && len(tagged) == 0 {
			continue
		}
		ports = append(ports, uniFiPortVLANInfo{
			label:          label,
			nativeID:       nativeID,
			taggedVLANMgmt: taggedMgmt,
			excludedIDs:    excluded,
			taggedIDs:      tagged,
		})
	}
	return ports
}

func sortedSetKeys(set map[string]struct{}) []string {
	if len(set) == 0 {
		return []string{}
	}
	out := make([]string, 0, len(set))
	for k := range set {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// buildUniFiVLANEntries maps UniFi site networks and optional per-port VLAN
// membership metadata onto sorted, deduplicated VLANEntry records.
func buildUniFiVLANEntries(networks []UniFiNetwork, details *UniFiDeviceDetails) []VLANEntry {
	if len(networks) == 0 {
		return []VLANEntry{}
	}

	ports := extractUniFiPortVLANInfos(details)

	type vlanAcc struct {
		name     string
		status   string
		tagged   map[string]struct{}
		untagged map[string]struct{}
	}
	byVLAN := make(map[int32]*vlanAcc, len(networks))

	for i := range networks {
		n := networks[i]
		vlanID, ok := n.resolvedVLANID()
		if !ok {
			continue
		}

		status := snmpStateActive
		if !n.isEnabled() {
			status = snmpStateDisabled
		}
		name := strings.TrimSpace(n.Name)
		netID := strings.TrimSpace(n.ID)
		isDefault := n.isDefault()

		acc := byVLAN[vlanID]
		if acc == nil {
			acc = &vlanAcc{
				name:     name,
				status:   status,
				tagged:   make(map[string]struct{}),
				untagged: make(map[string]struct{}),
			}
			byVLAN[vlanID] = acc
		} else {
			if acc.name == "" && name != "" {
				acc.name = name
			}
			if status == snmpStateActive {
				acc.status = snmpStateActive
			}
		}

		if netID == "" && !isDefault {
			continue
		}

		for _, port := range ports {
			isNative := (netID != "" && port.nativeID == netID) ||
				(port.nativeID == "" && port.taggedVLANMgmt != "" && isDefault)
			if isNative {
				acc.untagged[port.label] = struct{}{}
				continue
			}

			if netID == "" {
				continue
			}
			if _, excluded := port.excludedIDs[netID]; excluded {
				continue
			}
			if _, explicitTagged := port.taggedIDs[netID]; explicitTagged {
				acc.tagged[port.label] = struct{}{}
				continue
			}
			switch port.taggedVLANMgmt {
			case "auto", "all", "allow_all":
				acc.tagged[port.label] = struct{}{}
			}
		}
	}

	if len(byVLAN) == 0 {
		return []VLANEntry{}
	}

	vlanIDs := make([]int32, 0, len(byVLAN))
	for id := range byVLAN {
		vlanIDs = append(vlanIDs, id)
	}
	sort.Slice(vlanIDs, func(i, j int) bool { return vlanIDs[i] < vlanIDs[j] })

	if len(vlanIDs) > defaultMaxL2VLANEntries {
		vlanIDs = vlanIDs[:defaultMaxL2VLANEntries]
	}

	entries := make([]VLANEntry, 0, len(vlanIDs))
	for _, id := range vlanIDs {
		acc := byVLAN[id]
		entries = append(entries, VLANEntry{
			VLANID:        id,
			Name:          acc.name,
			Status:        acc.status,
			TaggedPorts:   sortedSetKeys(acc.tagged),
			UntaggedPorts: sortedSetKeys(acc.untagged),
		})
	}
	return entries
}

func isUniFiVLANDevice(device *UniFiDevice, details *UniFiDeviceDetails) bool {
	if device == nil {
		return false
	}
	if len(device.Features) > 0 {
		for _, feature := range device.Features {
			switch strings.ToLower(strings.TrimSpace(feature)) {
			case "switching", "gateway", "routing", "router", "udm", "ugw", "uxg", "usw":
				return true
			}
		}
		return false
	}
	if details != nil && (len(details.normalizedPortTable()) > 0 || len(details.Interfaces.Ports) > 0) {
		return true
	}
	if len(device.Interfaces) > 0 {
		var ifaces UniFiInterfaces
		if err := json.Unmarshal(device.Interfaces, &ifaces); err == nil && len(ifaces.Ports) > 0 {
			return true
		}
	}
	return false
}

func shouldCollectUniFiVLANs(job *DiscoveryJob) bool {
	if job == nil || job.Params == nil || job.Params.Type == "" {
		return true
	}
	return job.Params.Type == DiscoveryTypeFull || job.Params.Type == DiscoveryTypeTopology
}

func (e *DiscoveryEngine) publishUniFiVLANSnapshot(
	ctx context.Context,
	job *DiscoveryJob,
	pub L2InventoryPublisher,
	deviceUID string,
	targetIP string,
	vlans []VLANEntry,
) {
	if pub == nil || strings.TrimSpace(deviceUID) == "" || len(vlans) == 0 {
		return
	}
	if ctx == nil {
		ctx = job.ctx
	}
	if ctx == nil {
		ctx = context.Background()
	}

	snapshot := &L2InventorySnapshot{
		DeviceUID:       deviceUID,
		TargetIP:        targetIP,
		Generation:      time.Now().UnixNano(),
		ObservedAt:      time.Now().UTC(),
		Complete:        false,
		CompletedTables: []string{},
		VLANs:           vlans,
		STPPorts:        []STPPortEntry{},
		ARPEntries:      []ARPEntry{},
		FDBEntries:      []FDBEntry{},
		LAGMembers:      []LAGMemberEntry{},
	}

	if err := pub.PublishL2Inventory(ctx, snapshot); err != nil {
		e.logger.Debug().
			Str("job_id", job.ID).
			Str("device_uid", deviceUID).
			Str("target_ip", targetIP).
			Err(err).
			Msg("Failed to publish UniFi L2 VLAN snapshot")
	}
}
