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
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/models"
	netprobepb "github.com/carverauto/serviceradar/proto/agent/netprobe/v1"
	"github.com/stretchr/testify/require"
)

func TestActiveFingerprintToDiscoveredDeviceMapsSweepActiveMetadata(t *testing.T) {
	observed := time.Date(2026, 7, 14, 12, 0, 0, 0, time.UTC)
	device, err := activeFingerprintToDiscoveredDevice(&netprobepb.FingerprintEvent{
		Ip:                 "192.0.2.42",
		ProfileId:          string(models.DiscoverySourceSweepActive),
		InterfaceName:      "eth0",
		ObservedAtUnixNano: observed.UnixNano(),
		Evidence: &netprobepb.FingerprintEvent_LicenseClean{
			LicenseClean: &netprobepb.LicenseCleanFingerprint{
				OsMatch: &netprobepb.OsMatch{
					Name:         "OpenSSH",
					VersionRange: "9.8",
					OsFamily:     "Linux",
					Confidence:   0.925,
				},
				RecogSsh: &netprobepb.RecogFingerprintMatch{
					Product:  "OpenSSH",
					Version:  "9.8",
					OsFamily: "Linux",
				},
			},
		},
	}, activeFingerprintTranslationOptions{
		AgentID:     "agent-1",
		GatewayID:   "gw-1",
		CollectorIP: "192.0.2.1",
	})
	require.NoError(t, err)
	require.Equal(t, "192.0.2.42", device.GetIp())
	require.Equal(t, map[string]string{
		"discovery_source":                         "sweep_active",
		"source":                                   "sweep_active",
		"active_fingerprint.source":                "sweep_active",
		"active_fingerprint.interface":             "eth0",
		"active_fingerprint.observed_at":           observed.Format(time.RFC3339Nano),
		"active_fingerprint.observed_at_unix_nano": "1784030400000000000",
		"active_fingerprint.protocol":              "license_clean",
		"active_fingerprint.os.name":               "OpenSSH",
		"active_fingerprint.os.version_range":      "9.8",
		"active_fingerprint.os.family":             "Linux",
		"active_fingerprint.os.confidence":         "0.925",
		"active_fingerprint.recog.ssh.product":     "OpenSSH",
		"active_fingerprint.recog.ssh.version":     "9.8",
		"active_fingerprint.recog.ssh.os_family":   "Linux",
		"_alias_last_seen_ip":                      "192.0.2.42",
		"_alias_collector_ip":                      "192.0.2.1",
		"_alias_last_seen_at":                      observed.Format(time.RFC3339Nano),
		"ip_alias:192.0.2.42":                      observed.Format(time.RFC3339Nano),
		"agent_id":                                 "agent-1",
		"gateway_id":                               "gw-1",
	}, device.GetMetadata())
}

func TestActiveFingerprintToDiscoveredDeviceValidation(t *testing.T) {
	tests := []struct {
		name  string
		event *netprobepb.FingerprintEvent
		want  error
	}{
		{name: "nil", event: nil, want: errNilActiveFingerprintEvent},
		{name: "missing ip", event: &netprobepb.FingerprintEvent{}, want: errActiveFingerprintEventMissing},
		{name: "missing license_clean", event: &netprobepb.FingerprintEvent{Ip: "192.0.2.10"}, want: errActiveFingerprintEventMissing},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := activeFingerprintToDiscoveredDevice(tt.event, activeFingerprintTranslationOptions{})
			require.True(t, errors.Is(err, tt.want), "got %v, want %v", err, tt.want)
		})
	}
}

func TestServerActiveFingerprintQueueIsBoundedAndIgnoresNil(t *testing.T) {
	const capacity = 1024
	event := func(i int) *netprobepb.FingerprintEvent {
		return &netprobepb.FingerprintEvent{Ip: "192.0.2.10", InterfaceName: fmt.Sprintf("if%d", i)}
	}

	s := &Server{}
	for i := 0; i < capacity-1; i++ {
		s.enqueueActiveFingerprint(event(i))
	}
	s.enqueueActiveFingerprint(nil)
	for i := capacity - 1; i < capacity+5; i++ {
		s.enqueueActiveFingerprint(event(i))
	}

	drained := s.drainActiveFingerprints(2 * capacity)
	require.Len(t, drained, capacity)
	for i, got := range drained {
		require.Equal(t, fmt.Sprintf("if%d", i), got.GetInterfaceName())
	}
	require.Empty(t, s.drainActiveFingerprints(2*capacity))
}
