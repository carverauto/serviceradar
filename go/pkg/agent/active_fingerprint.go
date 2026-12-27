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
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/models"
	netprobepb "github.com/carverauto/serviceradar/proto/agent/netprobe/v1"
	discoverypb "github.com/carverauto/serviceradar/proto/discovery"
)

const (
	defaultActiveFingerprintBuffer = 1024
	metadataActiveFingerprintBase  = "active_fingerprint"
)

var (
	errNilActiveFingerprintEvent     = errors.New("active fingerprint event is nil")
	errActiveFingerprintEventMissing = errors.New("active fingerprint event is missing required fields")
)

type activeFingerprintTranslationOptions struct {
	AgentID     string
	GatewayID   string
	CollectorIP string
}

func (s *Server) activeFingerprintQueue() chan *netprobepb.FingerprintEvent {
	s.activeFingerprintsOnce.Do(func() {
		s.activeFingerprints = make(chan *netprobepb.FingerprintEvent, defaultActiveFingerprintBuffer)
	})
	return s.activeFingerprints
}

func (s *Server) enqueueActiveFingerprint(event *netprobepb.FingerprintEvent) {
	if event == nil {
		return
	}

	queue := s.activeFingerprintQueue()
	select {
	case queue <- event:
	default:
	}
}

func (s *Server) drainActiveFingerprints(max int) []*netprobepb.FingerprintEvent {
	if max <= 0 {
		max = defaultActiveFingerprintBuffer
	}

	queue := s.activeFingerprintQueue()
	events := make([]*netprobepb.FingerprintEvent, 0, max)
	for len(events) < max {
		select {
		case event := <-queue:
			if event != nil {
				events = append(events, event)
			}
		default:
			return events
		}
	}

	return events
}

func activeFingerprintToDiscoveredDevice(
	event *netprobepb.FingerprintEvent,
	opts activeFingerprintTranslationOptions,
) (*discoverypb.DiscoveredDevice, error) {
	if event == nil {
		return nil, errNilActiveFingerprintEvent
	}
	ip := strings.TrimSpace(event.GetIp())
	if ip == "" {
		return nil, fmt.Errorf("%w: ip", errActiveFingerprintEventMissing)
	}
	evidence, ok := event.GetEvidence().(*netprobepb.FingerprintEvent_LicenseClean)
	if !ok || evidence.LicenseClean == nil {
		return nil, fmt.Errorf("%w: license_clean evidence", errActiveFingerprintEventMissing)
	}

	source := string(models.DiscoverySourceSweepActive)
	base := metadataActiveFingerprintBase
	metadata := map[string]string{
		"discovery_source":    source,
		"source":              source,
		base + ".source":      source,
		"_alias_last_seen_ip": ip,
	}
	if agentID := strings.TrimSpace(opts.AgentID); agentID != "" {
		metadata["agent_id"] = agentID
	}
	if gatewayID := strings.TrimSpace(opts.GatewayID); gatewayID != "" {
		metadata["gateway_id"] = gatewayID
	}
	if collectorIP := strings.TrimSpace(opts.CollectorIP); collectorIP != "" {
		metadata["_alias_collector_ip"] = collectorIP
	}
	if iface := strings.TrimSpace(event.GetInterfaceName()); iface != "" {
		metadata[base+".interface"] = iface
	}
	if nano := event.GetObservedAtUnixNano(); nano > 0 {
		timestamp := time.Unix(0, nano).UTC().Format(time.RFC3339Nano)
		metadata[base+".observed_at"] = timestamp
		metadata[base+".observed_at_unix_nano"] = strconv.FormatInt(nano, 10)
		metadata["_alias_last_seen_at"] = timestamp
		metadata["ip_alias:"+ip] = timestamp
	} else {
		metadata["ip_alias:"+ip] = ""
	}

	addActiveLicenseCleanMetadata(metadata, evidence.LicenseClean, base)

	return &discoverypb.DiscoveredDevice{
		Ip:       ip,
		Metadata: metadata,
	}, nil
}

func addActiveLicenseCleanMetadata(
	metadata map[string]string,
	fingerprint *netprobepb.LicenseCleanFingerprint,
	base string,
) {
	metadata[base+".protocol"] = "license_clean"
	if osMatch := fingerprint.GetOsMatch(); osMatch != nil {
		metadata[base+".os.name"] = strings.TrimSpace(osMatch.GetName())
		metadata[base+".os.version_range"] = strings.TrimSpace(osMatch.GetVersionRange())
		metadata[base+".os.family"] = strings.TrimSpace(osMatch.GetOsFamily())
		metadata[base+".os.confidence"] = strconv.FormatFloat(float64(osMatch.GetConfidence()), 'f', 3, 32)
	}
	if recog := fingerprint.GetRecogHttp(); recog != nil {
		addActiveRecogMetadata(metadata, base, "http", recog)
	}
	if recog := fingerprint.GetRecogSsh(); recog != nil {
		addActiveRecogMetadata(metadata, base, "ssh", recog)
	}
	if recog := fingerprint.GetRecogSmb(); recog != nil {
		addActiveRecogMetadata(metadata, base, "smb", recog)
	}
	if recog := fingerprint.GetRecogFtp(); recog != nil {
		addActiveRecogMetadata(metadata, base, "ftp", recog)
	}
	if recog := fingerprint.GetRecogTelnet(); recog != nil {
		addActiveRecogMetadata(metadata, base, "telnet", recog)
	}
	if recog := fingerprint.GetRecogSmtp(); recog != nil {
		addActiveRecogMetadata(metadata, base, "smtp", recog)
	}
	if recog := fingerprint.GetRecogRdp(); recog != nil {
		addActiveRecogMetadata(metadata, base, "rdp", recog)
	}
	if recog := fingerprint.GetRecogDns(); recog != nil {
		addActiveRecogMetadata(metadata, base, "dns", recog)
	}
	if recog := fingerprint.GetRecogNtp(); recog != nil {
		addActiveRecogMetadata(metadata, base, "ntp", recog)
	}
}

func addActiveRecogMetadata(
	metadata map[string]string,
	base string,
	protocol string,
	match *netprobepb.RecogFingerprintMatch,
) {
	prefix := base + ".recog." + protocol
	metadata[prefix+".product"] = strings.TrimSpace(match.GetProduct())
	metadata[prefix+".version"] = strings.TrimSpace(match.GetVersion())
	metadata[prefix+".os_family"] = strings.TrimSpace(match.GetOsFamily())
}
