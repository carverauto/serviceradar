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

package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	agentnetprobe "github.com/carverauto/serviceradar/go/pkg/agent/netprobe"
	"github.com/carverauto/serviceradar/go/pkg/agent/remoteaccess"
	"github.com/carverauto/serviceradar/go/pkg/agent/sidecar"
	"github.com/carverauto/serviceradar/go/pkg/agent/updaterflags"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mtr"
	"github.com/carverauto/serviceradar/go/pkg/scan"
	"github.com/carverauto/serviceradar/proto"
)

const (
	capabilityHostNetworkVisibility                       = "host-network-visibility"
	capabilityHostNetworkVisibilityFingerprintEnabled     = "host-network-visibility.fingerprint.enabled"
	capabilityHostNetworkVisibilityFingerprintUnavailable = "host-network-visibility.fingerprint.unavailable"
	capabilityHostNetworkVisibilityDPIUnavailable         = "host-network-visibility.dpi.unavailable"
	capabilityHostNetworkVisibilityFlowUnavailable        = "host-network-visibility.flow_attribution.unavailable"
	capabilityHostNetworkVisibilitySnapshotUnavailable    = "host-network-visibility.process_snapshot.unavailable"
	capabilityAddonNativeHost                             = "addon.native.host"
	capabilityAddonNativeHostUnavailable                  = "addon.native.host.unavailable"
	capabilityAddonDevices                                = "addon_devices"
	capabilityAddonSystemdUpdater                         = "addon.systemd.updater"
	capabilityAddonSystemdUpdaterUnavailable              = "addon.systemd.updater.unavailable"
	capabilitySweepBannerGrab                             = "sweep.banner_grab"
	capabilitySweepBannerGrabAvailable                    = "sweep.banner_grab.available"
	capabilitySweepBannerGrabUnavailable                  = "sweep.banner_grab.unavailable"
	pluginHostAuthorityCapabilityV1                       = "plugin-host-authority:v1"
	proxmoxSemanticConnectorCapabilityV1                  = "proxmox-semantic-connector:v1"
	proxmoxConsolePolicyBindingCapabilityV1               = "proxmox-console-policy-binding:v1"
	proxmoxIdentityCapabilityV3                           = "proxmox-identity:v3"
	// credentialBrokerResolveByBindingCapability: host bindings may arrive
	// with grant scope only, and the agent resolves them by assignment and
	// binding id; core issues the grant at use.
	credentialBrokerResolveByBindingCapability = "credential_broker_resolve_by_binding"
	// cameraSourceResolutionCapability: camera.open_relay may carry
	// source_resolver instead of source_url, and this agent derives the
	// stream address from the discovering plugin assignment.
	cameraSourceResolutionCapability = "camera_source_resolution"
	// cameraSnapshotCapability: this agent handles camera.capture_snapshot,
	// fetching one still through the camera's discovering plugin assignment.
	cameraSnapshotCapability = "camera_snapshot"
	// cameraPTZCapability: this agent handles CameraPtzRequest frames on the
	// control stream.
	cameraPTZCapability = "camera_ptz"
	// cameraPTZPrepareCapability: it also handles the prepare frame.
	cameraPTZPrepareCapability = "camera_ptz_prepare"
	// capabilityConfigPushChunks: this agent reassembles a control-stream config
	// push sent as AgentConfigChunks, so the gateway can push configs larger than
	// one gRPC message.
	capabilityConfigPushChunks = "config_push_chunks"
	// capabilityNetperf: this agent implements the embedded pure-Go netperf
	// Spoke Sender and opt-in Hub Responder roles and handles netperf.run.
	capabilityNetperf = "netperf"
	// capabilitySweepCancel: this agent handles sweep.cancel_group, aborting a
	// group's in-flight run without streaming its partial results.
	capabilitySweepCancel = "sweep_cancel"
	// capabilitySweepSharedTargets: this agent parses sweep config in the
	// shared-targets/v1 format (device table + per-query target sets), so
	// core may stop embedding device targets per group for it.
	capabilitySweepSharedTargets = "sweep-config-shared-targets:v1"
	// capabilitySNMPSharedOIDs: this agent parses SNMP config in the
	// shared-oids/v1 format (top-level oid_sets + per-target oid_set key), so
	// core may stop repeating OID lists per target for it.
	capabilitySNMPSharedOIDs = "snmp-config-shared-oids:v1"
	// capabilityICMP / capabilityICMPUnavailable: whether the ICMP sweep
	// scanner can open its raw sockets. Core withholds ICMP sweep work from an
	// agent reporting the unavailable marker.
	capabilityICMP            = "icmp"
	capabilityICMPUnavailable = "icmp.unavailable"
	// capabilityMTRUnavailable: no ICMP socket for MTR, raw or unprivileged.
	// Core withholds the MTR sweep mode from an agent reporting it.
	capabilityMTRUnavailable = "mtr.unavailable"
	// capabilitySweepLeaseV1: this agent reassembles, installs, and acks
	// core-pushed sweep schedule leases (SweepLeaseChunk), so the gateway may
	// send them.
	capabilitySweepLeaseV1 = "sweep_lease_v1"
	// capabilitySweepLeaseHelloDigests: this agent reports the digest of the
	// installed sweep lease payload per sweep group in its control hello, so
	// core can skip re-issuing a window the agent already holds.
	capabilitySweepLeaseHelloDigests = "sweep_lease_hello_digests:v1"

	agentCapabilityServiceName = "agent"
	agentCapabilityServiceType = "agent"
)

const (
	capabilityStatusAvailable              = "available"
	capabilityStatusUnavailable            = "unavailable"
	capabilityReasonNoEnabledSweepProfile  = "no_enabled_sweep_profile"
	capabilityReasonNetprobeUnavailable    = "netprobe_unavailable"
	capabilityReasonRecogCorpusUnavailable = "recog_corpus_unavailable"

	// systemdUnitFailed is systemd's ActiveState=failed and Result=failed value.
	systemdUnitFailed = "failed"
	// systemdResultStartLimitHit is the Result of a unit systemd stopped
	// restarting because it failed StartLimitBurst times inside
	// StartLimitIntervalSec.
	systemdResultStartLimitHit = "start-limit-hit"
	addonStateWaiting          = "waiting"
	addonStateHealthy          = "healthy"
)

type capabilityStatusPayload struct {
	Status string `json:"status"`
	Reason string `json:"reason,omitempty"`
}

type hostNetworkVisibilityCapabilityStatus struct {
	Fingerprint     string                         `json:"fingerprint"`
	DPI             string                         `json:"dpi"`
	FlowAttribution string                         `json:"flow_attribution"`
	ProcessSnapshot string                         `json:"process_snapshot"`
	RunningAsRoot   bool                           `json:"running_as_root,omitempty"`
	CorpusRevisions *agentnetprobe.CorpusRevisions `json:"corpus_revisions,omitempty"`
}

type sweepCapabilityStatus struct {
	BannerGrab capabilityStatusPayload `json:"banner_grab"`
}

type remoteCaptureStatus struct {
	Active       bool `json:"active"`
	SessionCount int  `json:"session_count"`
}

type agentCapabilityStatusPayload struct {
	Capabilities          []string                              `json:"capabilities"`
	HostNetworkVisibility hostNetworkVisibilityCapabilityStatus `json:"host_network_visibility"`
	Sweep                 sweepCapabilityStatus                 `json:"sweep"`
	RemoteCapture         remoteCaptureStatus                   `json:"remote_capture"`
	Sidecars              []*proto.SidecarStatus                `json:"sidecars,omitempty"`
	ConfigSectionStatuses []*proto.ConfigSectionStatus          `json:"config_section_statuses,omitempty"`
	OverflowedValueCount  int                                   `json:"overflowed_value_count,omitempty"`
	UnknownValueCount     int                                   `json:"unknown_value_count,omitempty"`
}

const (
	maxSidecarIdentifierBytes  = 256
	maxSidecarErrorBytes       = 65_536
	maxSidecarDetailKeys       = 32
	maxSidecarDetailKeyBytes   = 64
	maxSidecarDetailValueBytes = 256
)

func (p *PushLoop) buildAgentCapabilityGatewayStatus(
	cfg *ServerConfig,
	sidecarStatus sidecarStatusProvider,
	addonManager agentaddon.AddonManager,
) *proto.GatewayServiceStatus {
	sidecars := sidecarStatusesForStatus(sidecarStatus)

	var addonStatuses []agentaddon.Status
	if addonManager != nil {
		addonStatuses = addonManager.Status()
	}
	sidecars = append(sidecars, agentaddon.ToProtoStatuses(addonStatuses)...)
	sidecars = append(sidecars, p.systemdAddonStatuses(p.addonHost.runtimeRoot, sidecars)...)
	// Surface add-ons whose pushed-artifact delivery failed permanently (404, sha
	// mismatch, bad signature, …) so the control plane shows the failure instead of the
	// add-on silently vanishing. Skip any add-on that already has a real status entry
	// (a last-known-good process still running keeps reporting its actual state).
	sidecars = append(sidecars, p.addonDeliveryFailureStatuses(sidecars)...)
	// Surface add-ons whose CONFIG section permanently fails to apply (e.g. netprobe
	// running on bootstrap-only config after a type-invalid config_json) as unhealthy —
	// unlike delivery failures this overrides a running entry, because the process is
	// alive but configured wrong.
	sidecars = append(sidecars, p.configApplyFailureStatuses(sidecars)...)

	corpusRevisions := p.netprobeCorpusRevisions()
	sweepBannerGrab := p.sweepBannerGrabCapabilityStatus(sidecars, corpusRevisions)
	capabilities := getAgentCapabilitiesForSidecarsWithRDPPath(
		cfg,
		sidecars,
		sweepBannerGrab.Status == capabilityStatusAvailable,
		p.remoteAccessRDPAdapterPath(),
		p.socketProbe(),
	)
	capabilities = append(capabilities, p.probeSystemdAddonUpdater().capabilities()...)
	capabilities = append(capabilities, addonCapabilities(addonStatuses)...)

	resp := buildAgentCapabilityStatusResponseWithConfigSections(
		capabilities,
		sidecars,
		p.helloConfigSectionStatuses(),
		p.netprobeRunningAsRoot(),
		corpusRevisions,
		sweepBannerGrab,
		p.netprobeActiveCaptureCount(),
	)
	return p.convertToGatewayStatus(resp, agentCapabilityServiceName, agentCapabilityServiceType)
}

func buildAgentCapabilityStatusResponse(
	capabilities []string,
	sidecars []*proto.SidecarStatus,
	runningAsRoot bool,
	corpusRevisions agentnetprobe.CorpusRevisions,
	sweepBannerGrab capabilityStatusPayload,
	activeCaptureCount int,
) *proto.StatusResponse {
	return buildAgentCapabilityStatusResponseWithConfigSections(
		capabilities,
		sidecars,
		nil,
		runningAsRoot,
		corpusRevisions,
		sweepBannerGrab,
		activeCaptureCount,
	)
}

func buildAgentCapabilityStatusResponseWithConfigSections(
	capabilities []string,
	sidecars []*proto.SidecarStatus,
	configSections []*proto.ConfigSectionStatus,
	runningAsRoot bool,
	corpusRevisions agentnetprobe.CorpusRevisions,
	sweepBannerGrab capabilityStatusPayload,
	activeCaptureCount int,
) *proto.StatusResponse {
	corpusRevisionPayload := &corpusRevisions
	if corpusRevisions == (agentnetprobe.CorpusRevisions{}) {
		corpusRevisionPayload = nil
	}

	sanitizedSidecars, overflowCount, unknownCount := sanitizeSidecarStatusesForCapabilityReport(sidecars)

	payload, err := json.Marshal(agentCapabilityStatusPayload{
		Capabilities: append([]string(nil), capabilities...),
		HostNetworkVisibility: hostNetworkVisibilityCapabilityStatus{
			Fingerprint:     hostNetworkVisibilityFingerprintStatus(capabilities),
			DPI:             "unavailable",
			FlowAttribution: "unavailable",
			ProcessSnapshot: "unavailable",
			RunningAsRoot:   runningAsRoot,
			CorpusRevisions: corpusRevisionPayload,
		},
		Sweep: sweepCapabilityStatus{
			BannerGrab: sweepBannerGrab,
		},
		RemoteCapture: remoteCaptureStatus{
			Active:       activeCaptureCount > 0,
			SessionCount: activeCaptureCount,
		},
		Sidecars:              sanitizedSidecars,
		ConfigSectionStatuses: configSections,
		OverflowedValueCount:  overflowCount,
		UnknownValueCount:     unknownCount,
	})
	if err != nil {
		payload = []byte(`{"error":"agent capability status marshal failed"}`)
	}

	return &proto.StatusResponse{
		Available:   true,
		Message:     payload,
		ServiceName: agentCapabilityServiceName,
		ServiceType: agentCapabilityServiceType,
	}
}

func sanitizeSidecarStatusesForCapabilityReport(
	sidecars []*proto.SidecarStatus,
) ([]*proto.SidecarStatus, int, int) {
	if len(sidecars) == 0 {
		return nil, 0, 0
	}

	overflowCount := 0
	unknownCount := 0
	out := make([]*proto.SidecarStatus, 0, len(sidecars))

	boundIdentifier := func(val string) string {
		if len(val) <= maxSidecarIdentifierBytes {
			return val
		}
		overflowCount++
		return fmt.Sprintf("[overflow:%d_bytes]", len(val))
	}
	boundError := func(val string) string {
		if len(val) <= maxSidecarErrorBytes {
			return val
		}
		overflowCount++
		return fmt.Sprintf("[overflow:%d_bytes]", len(val))
	}

	for _, s := range sidecars {
		if s == nil {
			continue
		}
		clone := &proto.SidecarStatus{
			Name:            boundIdentifier(s.GetName()),
			Pid:             s.GetPid(),
			RestartCount:    s.GetRestartCount(),
			LastHealthAt:    s.GetLastHealthAt(),
			LastError:       boundError(s.GetLastError()),
			Version:         boundIdentifier(s.GetVersion()),
			Arch:            boundIdentifier(s.GetArch()),
			DesiredVersion:  boundIdentifier(s.GetDesiredVersion()),
			ApplyError:      boundError(s.GetApplyError()),
			ApplyObservedAt: s.GetApplyObservedAt(),
			Details:         boundSidecarDetails(s.GetDetails(), &overflowCount),
		}

		state := strings.TrimSpace(s.GetState())
		if !knownSidecarState(state) {
			unknownCount++
			clone.State = cameraRelayStopStateUnknown
		} else {
			clone.State = state
		}

		disp := strings.TrimSpace(s.GetApplyDisposition())
		if disp != "" && disp != configSectionDispositionPermanent && disp != configSectionDispositionTransient {
			unknownCount++
			clone.ApplyDisposition = cameraRelayStopStateUnknown
		} else {
			clone.ApplyDisposition = disp
		}

		out = append(out, clone)
	}

	return out, overflowCount, unknownCount
}

func boundSidecarDetails(src map[string]string, overflowCount *int) map[string]string {
	if len(src) == 0 {
		return nil
	}

	keys := make([]string, 0, len(src))
	for k := range src {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	out := make(map[string]string, min(len(keys), maxSidecarDetailKeys))
	for i, k := range keys {
		if len(out) >= maxSidecarDetailKeys {
			*overflowCount += len(keys) - i
			break
		}
		v := src[k]
		if k == "" || len(k) > maxSidecarDetailKeyBytes || len(v) > maxSidecarDetailValueBytes {
			*overflowCount++
			continue
		}
		out[k] = v
	}

	if len(out) == 0 {
		return nil
	}
	return out
}

func knownSidecarState(state string) bool {
	switch strings.ToLower(strings.TrimSpace(state)) {
	case string(agentaddon.StateStopped),
		string(agentaddon.StateStarting),
		string(agentaddon.StateRunning),
		string(agentaddon.StateDegraded),
		string(agentaddon.StateUnhealthy),
		string(agentaddon.StateRestarting),
		string(agentaddon.StateCircuitOpen),
		"ready",
		addonStateWaiting,
		"staged",
		sweepLeaseStateActive,
		addonStateHealthy,
		systemdUnitFailed,
		"verification_failed":
		return true
	default:
		return false
	}
}

// systemdUpdaterSupport is what the installed agent-updater can do for
// systemd-supervised add-ons. devices is probed separately: an updater that
// predates --addon-devices still installs add-ons that declare none.
type systemdUpdaterSupport struct {
	probed    bool
	supported bool
	devices   bool
}

// capabilities is the advertisement for this support: nothing until probed.
func (s systemdUpdaterSupport) capabilities() []string {
	switch {
	case !s.probed:
		return nil
	case !s.supported:
		return []string{capabilityAddonSystemdUpdaterUnavailable}
	case s.devices:
		return []string{capabilityAddonSystemdUpdater, capabilityAddonDevices}
	default:
		return []string{capabilityAddonSystemdUpdater}
	}
}

func (p *PushLoop) probeSystemdAddonUpdater() systemdUpdaterSupport {
	if p == nil {
		return systemdUpdaterSupport{}
	}
	if p.systemdUpdaterSupportedFunc != nil {
		return p.systemdUpdaterSupportedFunc()
	}
	for _, failure := range p.addonDeliveryFailureSnapshot() {
		if strings.Contains(failure.reason, errReleaseUpdaterFlagUnsupported.Error()) &&
			!strings.Contains(failure.reason, "--"+updaterflags.AddonDevices) {
			return systemdUpdaterSupport{probed: true}
		}
	}
	if !runtimeSupportsNativeAddonHosting() {
		return systemdUpdaterSupport{}
	}

	p.systemdUpdaterProbeMu.Lock()
	defer p.systemdUpdaterProbeMu.Unlock()
	return p.systemdUpdaterProbe.probe(statFileIdentity(p.systemdUpdaterPath()), func(flags ...string) error {
		_, err := ValidatedPrivilegedAgentUpdaterPath(flags...)
		return err
	})
}

// systemdUpdaterProbeCache holds the last conclusive probe of the installed
// agent-updater, bound to that binary's identity so a replaced updater is
// probed again.
type systemdUpdaterProbeCache struct {
	identity string
	support  systemdUpdaterSupport
}

// probe reports what the updater with this identity supports. check validates
// that the updater accepts the given flags. Only a conclusive answer is cached:
// a probe that fails for any reason other than an unsupported flag (a timeout,
// an exec failure) is retried on the next call.
func (c *systemdUpdaterProbeCache) probe(identity string, check func(flags ...string) error) systemdUpdaterSupport {
	if c.support.probed && c.identity == identity {
		return c.support
	}

	err := check(updaterflags.AddonVersion, updaterflags.AddonBinary)
	switch {
	case errors.Is(err, errReleaseUpdaterFlagUnsupported):
		*c = systemdUpdaterProbeCache{identity: identity, support: systemdUpdaterSupport{probed: true}}
	case err != nil:
		return systemdUpdaterSupport{}
	default:
		devicesErr := check(updaterflags.AddonDevices)
		if devicesErr != nil && !errors.Is(devicesErr, errReleaseUpdaterFlagUnsupported) {
			return systemdUpdaterSupport{probed: true, supported: true}
		}
		*c = systemdUpdaterProbeCache{
			identity: identity,
			support:  systemdUpdaterSupport{probed: true, supported: true, devices: devicesErr == nil},
		}
	}
	return c.support
}

func sidecarStatusesForStatus(provider sidecarStatusProvider) []*proto.SidecarStatus {
	if provider == nil {
		return nil
	}

	return sidecar.ToProtoStatuses(provider.Status())
}

type agentCapabilityOptions struct {
	enhancedBPF                             bool
	desktopRDP                              bool
	hostNetworkVisibilitySupported          bool
	hostNetworkVisibilityFingerprintEnabled bool
	nativeAddonHost                         bool
	sweepBannerGrabAvailable                bool
	bumblebee                               bool
	endpointInventory                       bool
	icmpAvailable                           bool
	mtrAvailable                            bool
	mtrTCPSyn                               bool
	tcpSynIPv6Unavailable                   bool
}

func (p *PushLoop) getAgentCapabilities(cfg *ServerConfig) []string {
	if p == nil || p.server == nil {
		return getAgentCapabilitiesForSidecars(cfg, nil, false, socketProbe{})
	}

	p.server.mu.RLock()
	sidecarStatus := p.server.sidecarStatus
	p.server.mu.RUnlock()

	capabilities := getAgentCapabilitiesForSidecars(cfg, sidecarStatusesForStatus(sidecarStatus), false, p.socketProbe())
	capabilities = append(capabilities, p.probeSystemdAddonUpdater().capabilities()...)

	return capabilities
}

// socketProbe is the socket probe the Server took when it was built, plus the
// raw IPv6 SYN verdict a refused leased slot latched since. Without a Server
// nothing was probed, so ICMP and MTR report unavailable.
func (p *PushLoop) socketProbe() socketProbe {
	if p == nil || p.server == nil {
		return socketProbe{}
	}

	probe := p.server.sockets
	probe.tcpSynIPv6Unavailable = p.server.tcpSynIPv6Unavailable.Load()

	return probe
}

func (p *PushLoop) netprobeRunningAsRoot() bool {
	if p == nil || p.server == nil {
		return false
	}

	p.server.mu.RLock()
	netprobeSidecar := p.server.netprobeSidecar
	p.server.mu.RUnlock()
	if netprobeSidecar == nil {
		return false
	}

	return netprobeSidecar.RunningAsRoot()
}

func (p *PushLoop) netprobeCorpusRevisions() agentnetprobe.CorpusRevisions {
	if p == nil || p.server == nil {
		return agentnetprobe.CorpusRevisions{}
	}

	p.server.mu.RLock()
	netprobeSidecar := p.server.netprobeSidecar
	p.server.mu.RUnlock()
	if netprobeSidecar == nil {
		return agentnetprobe.CorpusRevisions{}
	}

	return netprobeSidecar.CorpusRevisions()
}

func (p *PushLoop) netprobeActiveCaptureCount() int {
	if p == nil || p.server == nil {
		return 0
	}

	p.server.mu.RLock()
	netprobeSidecar := p.server.netprobeSidecar
	p.server.mu.RUnlock()
	if netprobeSidecar == nil {
		return 0
	}

	return netprobeSidecar.ActiveCaptureCount()
}

func (p *PushLoop) sweepBannerGrabCapabilityStatus(
	sidecars []*proto.SidecarStatus,
	corpusRevisions agentnetprobe.CorpusRevisions,
) capabilityStatusPayload {
	if p == nil || p.server == nil || !p.server.BannerGrabEnabled() {
		return capabilityStatusPayload{
			Status: capabilityStatusUnavailable,
			Reason: capabilityReasonNoEnabledSweepProfile,
		}
	}
	if !hasHealthyNetprobeSidecar(sidecars) {
		return capabilityStatusPayload{
			Status: capabilityStatusUnavailable,
			Reason: capabilityReasonNetprobeUnavailable,
		}
	}
	if !corpusRevisions.RecogCorpusLoaded {
		return capabilityStatusPayload{
			Status: capabilityStatusUnavailable,
			Reason: capabilityReasonRecogCorpusUnavailable,
		}
	}

	return capabilityStatusPayload{Status: capabilityStatusAvailable}
}

func getAgentCapabilitiesForSidecars(
	cfg *ServerConfig,
	sidecars []*proto.SidecarStatus,
	sweepBannerGrabAvailable bool,
	sockets socketProbe,
) []string {
	return getAgentCapabilitiesForSidecarsWithRDPPath(
		cfg,
		sidecars,
		sweepBannerGrabAvailable,
		remoteAccessRDPAdapterPathFromConfig(cfg),
		sockets,
	)
}

func getAgentCapabilitiesForSidecarsWithRDPPath(
	cfg *ServerConfig,
	sidecars []*proto.SidecarStatus,
	sweepBannerGrabAvailable bool,
	rdpAdapterPath string,
	sockets socketProbe,
) []string {
	return agentCapabilities(agentCapabilityOptions{
		enhancedBPF:                             remoteaccess.PlatformEnhancedRecordingAvailable(),
		desktopRDP:                              remoteAccessRDPCapabilityEnabledAtPath(cfg, rdpAdapterPath),
		hostNetworkVisibilitySupported:          supportsHostNetworkVisibility(runtime.GOOS, detectDeploymentType()),
		nativeAddonHost:                         runtimeSupportsNativeAddonHosting(),
		hostNetworkVisibilityFingerprintEnabled: hasHealthyNetprobeSidecar(sidecars),
		sweepBannerGrabAvailable:                sweepBannerGrabAvailable,
		bumblebee:                               cfg != nil && cfg.Bumblebee != nil && cfg.Bumblebee.Enabled,
		endpointInventory:                       cfg != nil && cfg.EndpointInventory != nil && cfg.EndpointInventory.Enabled,
		icmpAvailable:                           sockets.icmp.Available(),
		mtrAvailable:                            sockets.mtr,
		mtrTCPSyn:                               sockets.mtrTCPSyn,
		tcpSynIPv6Unavailable:                   sockets.tcpSynIPv6Unavailable,
	})
}

func agentCapabilities(options agentCapabilityOptions) []string {
	capabilities := make([]string, 0, 24)
	// ICMP and MTR unavailability is reported as an explicit marker. Core
	// withholds the work only from an agent that reports the marker: a
	// missing "icmp" cannot tell a failed probe from an agent that predates it.
	if options.icmpAvailable {
		capabilities = append(capabilities, capabilityICMP)
	} else {
		capabilities = append(capabilities, capabilityICMPUnavailable)
	}
	if !options.mtrAvailable {
		capabilities = append(capabilities, capabilityMTRUnavailable)
	}
	if options.tcpSynIPv6Unavailable {
		capabilities = append(capabilities, capabilityTCPSynIPv6Unavailable)
	}
	if options.mtrTCPSyn {
		// mtr_tcp_syn: TCP traces craft SYNs on one stable flow and report the
		// destination handshake diagnostics (raw TCP socket available).
		capabilities = append(capabilities, "mtr_tcp_syn")
	}
	if options.mtrAvailable {
		// mtr_protocol_set: this agent runs a bulk job's `protocols` list, one
		// trace per target and protocol, inside a single job.
		capabilities = append(capabilities, "mtr", "mtr_protocol_set")
	}
	capabilities = append(capabilities,
		sweepType,
		capabilitySweepCancel,
		capabilitySweepSharedTargets,
		commandTypeAdhocScan,
		capabilityConfigPushChunks,
		capabilitySweepLeaseV1,
		capabilitySweepLeaseHelloDigests,
		capabilitySweepLeasePlanChecksV1,
		"snmp",
		capabilitySNMPSharedOIDs,
		"mapper",
		"sync",
		"sysmon",
		capabilityNetperf,
		remoteaccess.CapabilityRemoteAccess,
		remoteaccess.CapabilityRemoteAccessSSH,
		remoteaccess.CapabilityRemoteAccessApp,
		remoteaccess.CapabilityRemoteAccessTCP,
		remoteaccess.CapabilityRemoteAccessFile,
		remoteaccess.CapabilityRemoteAccessSFTP,
		remoteaccess.CapabilityRemoteAccessRecording,
		pluginHostAuthorityCapabilityV1,
		proxmoxSemanticConnectorCapabilityV1,
		proxmoxConsolePolicyBindingCapabilityV1,
		proxmoxIdentityCapabilityV3,
		credentialBrokerResolveByBindingCapability,
		cameraSourceResolutionCapability,
		cameraSnapshotCapability,
		cameraPTZCapability,
		cameraPTZPrepareCapability,
		// grpc_request: the Wasm runtime provides the grpc_unary host
		// function, so core can admit packages that declare it.
		pluginCapabilityGRPCRequest,
		// get_target_page, http_request_batch, emit_inventory_batch: the Wasm
		// runtime provides the fleet-scale host functions, so core can admit
		// packages whose static Wasm imports require them.
		pluginCapabilityGetTargetPage,
		pluginCapabilityHTTPRequestBatch,
		pluginCapabilityEmitInventoryBatch,
	)
	if options.hostNetworkVisibilitySupported {
		capabilities = append(capabilities, capabilityHostNetworkVisibility)
	}
	capabilities = append(capabilities,
		capabilityHostNetworkVisibilityDPIUnavailable,
		capabilityHostNetworkVisibilityFlowUnavailable,
		capabilityHostNetworkVisibilitySnapshotUnavailable,
		capabilitySweepBannerGrab,
	)

	if options.hostNetworkVisibilityFingerprintEnabled {
		capabilities = append(capabilities, capabilityHostNetworkVisibilityFingerprintEnabled)
	} else {
		capabilities = append(capabilities, capabilityHostNetworkVisibilityFingerprintUnavailable)
	}
	if options.sweepBannerGrabAvailable {
		capabilities = append(capabilities, capabilitySweepBannerGrabAvailable)
	} else {
		capabilities = append(capabilities, capabilitySweepBannerGrabUnavailable)
	}

	// Reported as an explicit pair. A containerized agent cannot install systemd-
	// supervised native add-ons, so the control plane must be told outright rather than
	// left to infer it from deployment type -- otherwise it keeps such an agent in
	// rollout target sets for systemd add-ons where it can never report health. It
	// still runs agent-sidecar add-ons, which the control plane keeps targeting.
	if options.nativeAddonHost {
		capabilities = append(capabilities, capabilityAddonNativeHost)
	} else {
		capabilities = append(capabilities, capabilityAddonNativeHostUnavailable)
	}

	if options.bumblebee {
		capabilities = append(capabilities, "bumblebee")
	}
	if options.endpointInventory {
		capabilities = append(capabilities, "endpoint-inventory")
	}

	if options.enhancedBPF {
		capabilities = append(capabilities, remoteaccess.CapabilityRemoteAccessBPF)
	}
	if options.desktopRDP {
		capabilities = append(
			capabilities,
			remoteaccess.CapabilityRemoteAccessDesktop,
			remoteaccess.CapabilityRemoteAccessRDP,
		)
	}

	return capabilities
}

// socketProbe records which ICMP sweep and MTR sockets this process can open.
// tcpSynIPv6Unavailable is not probed at startup: raw IPv6 SYN depends on each
// sweep group's interface, so it is learned when a leased slot needs it.
type socketProbe struct {
	icmp                  scan.ICMPSocketProbe
	mtr                   bool
	mtrErr                error
	mtrTCPSyn             bool
	tcpSynIPv6Unavailable bool
}

// probeHostSockets opens and closes the sockets the ICMP sweep scanner and MTR
// need. Socket permission does not change while the agent runs, so the Server
// probes once when it is built and every capability report reads that result.
//
// The ICMP sweep scanner needs raw sockets, while MTR on Linux falls back to
// unprivileged ICMP, so an agent can trace without being able to sweep.
func probeHostSockets() socketProbe {
	probe := socketProbe{icmp: scan.ProbeICMPSockets()}

	sock, err := mtr.NewRawSocket(false)
	if err == nil {
		err = sock.Close()
	}

	probe.mtr = err == nil
	probe.mtrErr = err
	probe.mtrTCPSyn = probe.mtr && mtr.RawTCPProbeAvailable()

	return probe
}

// logSocketProbe reports the startup socket probe once, with the reason for
// each unavailable capability, so an agent that receives no ICMP sweep work
// says why in its own log.
func logSocketProbe(log logger.Logger, probe socketProbe) {
	if probe.icmp.Available() {
		log.Info().
			Bool("ipv4", probe.icmp.IPv4).
			Bool("ipv6", probe.icmp.IPv6).
			AnErr("ipv4Error", probe.icmp.IPv4Err).
			AnErr("ipv6Error", probe.icmp.IPv6Err).
			Msg("ICMP sweep capability available")
	} else {
		log.Warn().
			AnErr("ipv4Error", probe.icmp.IPv4Err).
			AnErr("ipv6Error", probe.icmp.IPv6Err).
			Msg("ICMP sweep capability unavailable: cannot open raw ICMP sockets " +
				"(needs CAP_NET_RAW or root); advertising icmp.unavailable, core will not assign ICMP sweeps")
	}

	if probe.mtr {
		log.Info().Bool("tcpSyn", probe.mtrTCPSyn).Msg("MTR capability available")
	} else {
		log.Warn().
			Err(probe.mtrErr).
			Msg("MTR capability unavailable: cannot open ICMP sockets; advertising mtr.unavailable")
	}
}

func hostNetworkVisibilityFingerprintStatus(capabilities []string) string {
	if containsCapability(capabilities, capabilityHostNetworkVisibilityFingerprintEnabled) {
		return "enabled"
	}

	return "unavailable"
}

type systemdUnitStatus struct {
	state        agentaddon.State
	pid          int
	restartCount int
	lastError    string
}

// systemdAddonStatuses synthesizes `addon:<id>` entries so systemd-managed native
// add-ons land in the control-plane AddonStatus read model. These add-ons are not
// supervised by the go-plugin add-on manager, so they otherwise have no `addon:` status.
// The version comes from the installed privileged bundle's `current` symlink (target
// `versions/<version>`), never from the staging tree, whose link names a candidate
// before it is installed; it is empty when the installed link cannot be read or
// an install is in progress. For add-ons that also expose a sidecar/IPC status such as
// netprobe, the richer sidecar state is folded in; standalone services such as
// workload-identity use systemd active state and MainPID.
func (p *PushLoop) systemdAddonStatuses(runtimeRoot string, sidecars []*proto.SidecarStatus) []*proto.SidecarStatus {
	if _, err := p.rehydrateSystemdAddonsFromRoot(resolveAddonArtifactRoot(runtimeRoot)); err != nil {
		p.logger.Warn().Err(err).Msg("Cannot establish installed systemd add-on units for status")
	}

	installed := p.systemdAddonSnapshot()
	if len(installed) == 0 {
		return nil
	}

	ids := make([]string, 0, len(installed))
	for id := range installed {
		ids = append(ids, id)
	}
	sort.Strings(ids)

	statuses := make([]agentaddon.Status, 0, len(ids))
	for _, id := range ids {
		st := p.systemdAddonStatus(runtimeRoot, id, installed[id], sidecars)
		if st.ID != "" {
			statuses = append(statuses, st)
		}
	}

	return agentaddon.ToProtoStatuses(statuses)
}

// netprobeAddonStatus is retained for focused tests and legacy call sites; the
// production path uses systemdAddonStatuses for every installed systemd add-on.
func (p *PushLoop) netprobeAddonStatus(runtimeRoot string, sidecars []*proto.SidecarStatus) *proto.SidecarStatus {
	id := agentnetprobe.DefaultSidecarName
	units := p.systemdAddonUnits(id)
	if len(units) == 0 {
		return nil
	}

	st := p.systemdAddonStatus(runtimeRoot, id, units, sidecars)
	out := agentaddon.ToProtoStatuses([]agentaddon.Status{st})
	if len(out) == 0 {
		return nil
	}

	return out[0]
}

func (p *PushLoop) systemdAddonSnapshot() map[string][]string {
	p.systemdAddonsMu.Lock()
	defer p.systemdAddonsMu.Unlock()

	var out map[string][]string
	for id, inv := range p.installedSystemdAddons {
		live := p.liveSystemdUnits(id, inv.Owned)
		if len(live) == 0 {
			continue
		}
		if out == nil {
			out = make(map[string][]string)
		}
		out[id] = live
	}

	return out
}

func (p *PushLoop) systemdAddonStatus(runtimeRoot, id string, units []string, sidecars []*proto.SidecarStatus) agentaddon.Status {
	st := agentaddon.Status{
		ID:      id,
		State:   agentaddon.StateStopped,
		Version: p.installedSystemdAddonVersion(runtimeRoot, id),
		Arch:    runtime.GOARCH,
	}

	foldedSidecar := foldSidecarStatus(&st, id, sidecars)
	if foldedSidecar && st.PID > 0 {
		return st
	}

	status := systemdAddonUnitStatusWithReader(units, p.readSystemdAddonUnitStatus)
	if !foldedSidecar || unitExplainsDeadSidecar(st.State, status.state) {
		st.State = status.state
		st.LastError = status.lastError
		st.RestartCount = status.restartCount
	}
	if st.PID <= 0 {
		st.PID = status.pid
	}
	if st.RestartCount <= 0 {
		st.RestartCount = status.restartCount
	}
	if st.LastError == "" {
		st.LastError = status.lastError
	}
	if st.LastHealthAt.IsZero() && status.state == agentaddon.StateRunning {
		st.LastHealthAt = time.Now().UTC()
	}

	return st
}

// unitExplainsDeadSidecar reports whether the systemd unit state should replace
// a folded IPC state. The IPC state refines a live process (running, or degraded
// with the add-on's own reason). When the agent cannot reach the process and the
// unit is not running either, the IPC error ("dial ... no such file") is only a
// symptom; the unit state (circuit_open, a failed exit status) is the cause.
func unitExplainsDeadSidecar(sidecarState, unitState agentaddon.State) bool {
	if sidecarState == agentaddon.StateRunning || sidecarState == agentaddon.StateDegraded {
		return false
	}

	return unitState != agentaddon.StateRunning
}

func foldSidecarStatus(st *agentaddon.Status, id string, sidecars []*proto.SidecarStatus) bool {
	for _, s := range sidecars {
		if s == nil || !strings.EqualFold(s.GetName(), id) {
			continue
		}

		st.State = agentaddon.State(s.GetState())
		st.PID = int(s.GetPid())
		st.RestartCount = int(s.GetRestartCount())
		st.LastError = s.GetLastError()
		if s.GetLastHealthAt() > 0 {
			st.LastHealthAt = time.Unix(0, s.GetLastHealthAt()).UTC()
		}

		return true
	}

	return false
}

func (p *PushLoop) readSystemdAddonUnitStatus(unit string) systemdUnitStatus {
	if p != nil && p.readSystemdUnitStatus != nil {
		return p.readSystemdUnitStatus(unit)
	}

	return readSystemdUnitStatusDefault(unit)
}

func systemdAddonUnitStatusWithReader(
	units []string,
	readUnitStatus func(string) systemdUnitStatus,
) systemdUnitStatus {
	if len(units) == 0 {
		return systemdUnitStatus{state: agentaddon.StateStopped}
	}

	// A timer is the cadence owner for timer-supervised add-ons. Prefer its
	// health over a backing oneshot service, whose most recent successful run is
	// normally inactive and whose transient activity must not mask an elapsed
	// timer with no future trigger.
	timerUnits := make([]string, 0, len(units))
	serviceUnits := make([]string, 0, len(units))
	for _, unit := range units {
		if strings.HasSuffix(strings.TrimSpace(unit), ".timer") {
			timerUnits = append(timerUnits, unit)
		} else {
			serviceUnits = append(serviceUnits, unit)
		}
	}
	if len(timerUnits) > 0 {
		timerStatus := systemdTimerUnitStatusWithReader(timerUnits, readUnitStatus)
		if timerStatus.state != agentaddon.StateRunning {
			return timerStatus
		}

		// An inactive oneshot service is expected between timer firings. A failed
		// service is not: preserve that failure instead of letting the healthy
		// timer hide it. An active service contributes the in-flight scan PID.
		for _, unit := range serviceUnits {
			status := readUnitStatus(unit)
			if status.state == agentaddon.StateUnhealthy {
				return status
			}
			if status.state == agentaddon.StateRunning && status.pid > 0 {
				timerStatus.pid = status.pid
			}
		}

		return timerStatus
	}

	best := systemdUnitStatus{state: agentaddon.StateStopped}
	for _, unit := range units {
		status := readUnitStatus(unit)
		switch status.state {
		case agentaddon.StateRunning:
			return status
		case agentaddon.StateStarting, agentaddon.StateRestarting:
			best = status
		case agentaddon.StateDegraded:
			// Not produced here: these states come from parsing `systemctl show`,
			// and degraded is an add-on HEALTH concept the unit view never sees.
			// Handled explicitly anyway, because a degraded add-on is running --
			// so if it ever does reach this path it must outrank every
			// not-running state rather than falling through as unknown.
			if best.state != agentaddon.StateRunning {
				best = status
			}
		case agentaddon.StateUnhealthy:
			if best.state == agentaddon.StateStopped {
				best = status
			}
		case agentaddon.StateStopped, agentaddon.StateCircuitOpen:
			if best.state == agentaddon.StateStopped {
				best = status
			}
		}
	}

	return best
}

func systemdTimerUnitStatusWithReader(
	units []string,
	readUnitStatus func(string) systemdUnitStatus,
) systemdUnitStatus {
	best := systemdUnitStatus{state: agentaddon.StateStopped}
	for _, unit := range units {
		status := readUnitStatus(unit)
		switch status.state {
		case agentaddon.StateUnhealthy, agentaddon.StateCircuitOpen:
			return status
		case agentaddon.StateRunning:
			best = status
		case agentaddon.StateDegraded:
			// See the note in the service variant: unreachable from systemd
			// parsing, but degraded means running, so it outranks anything that
			// is not running.
			if best.state != agentaddon.StateRunning {
				best = status
			}
		case agentaddon.StateStarting, agentaddon.StateRestarting:
			if best.state != agentaddon.StateRunning {
				best = status
			}
		case agentaddon.StateStopped:
			if best.state == agentaddon.StateStopped {
				best = status
			}
		}
	}

	return best
}

func readSystemdUnitStatusDefault(unit string) systemdUnitStatus {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	cmd := exec.CommandContext(
		ctx,
		"systemctl",
		"show",
		"--property=ActiveState",
		"--property=SubState",
		"--property=MainPID",
		"--property=Result",
		"--property=ExecMainStatus",
		"--property=NextElapseUSecRealtime",
		"--property=NextElapseUSecMonotonic",
		"--property=NRestarts",
		unit,
	)
	out, err := cmd.Output()
	if err != nil {
		return systemdUnitStatus{
			state:     agentaddon.StateUnhealthy,
			lastError: fmt.Sprintf("systemctl show %s failed: %v", unit, err),
		}
	}

	return parseSystemdUnitStatusOutputForUnit(unit, string(out))
}

func parseSystemdUnitStatusOutput(out string) systemdUnitStatus {
	return parseSystemdUnitStatusOutputForUnit("", out)
}

func parseSystemdUnitStatusOutputForUnit(unit string, out string) systemdUnitStatus {
	activeState := ""
	subState := ""
	nextRealtime := ""
	nextMonotonic := ""
	result := ""
	execMainStatus := ""
	pid := 0
	restartCount := 0

	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}

		switch strings.TrimSpace(key) {
		case "ActiveState":
			activeState = strings.TrimSpace(value)
		case "SubState":
			subState = strings.TrimSpace(value)
		case "Result":
			result = strings.TrimSpace(value)
		case "ExecMainStatus":
			execMainStatus = strings.TrimSpace(value)
		case "MainPID":
			if parsed, parseErr := strconv.Atoi(strings.TrimSpace(value)); parseErr == nil && parsed > 0 {
				pid = parsed
			}
		case "NRestarts":
			if parsed, parseErr := strconv.Atoi(strings.TrimSpace(value)); parseErr == nil && parsed > 0 {
				restartCount = parsed
			}
		case "NextElapseUSecRealtime":
			nextRealtime = strings.TrimSpace(value)
		case "NextElapseUSecMonotonic":
			nextMonotonic = strings.TrimSpace(value)
		}
	}
	if strings.HasSuffix(strings.TrimSpace(unit), ".timer") && activeState == "active" {
		if subState != "waiting" && subState != "running" {
			reportedSubState := subState
			if reportedSubState == "" {
				reportedSubState = "unknown"
			}
			return systemdUnitStatus{
				state:        agentaddon.StateUnhealthy,
				pid:          pid,
				restartCount: restartCount,
				lastError:    fmt.Sprintf("systemd timer is %s with no scheduled trigger", reportedSubState),
			}
		}
		if subState == "waiting" && !finiteSystemdTimerNext(nextRealtime) && !finiteSystemdTimerNext(nextMonotonic) {
			return systemdUnitStatus{
				state:        agentaddon.StateUnhealthy,
				pid:          pid,
				restartCount: restartCount,
				lastError:    "systemd timer has no finite next trigger",
			}
		}
	}

	switch activeState {
	case "active":
		return systemdUnitStatus{state: agentaddon.StateRunning, pid: pid, restartCount: restartCount}
	case "activating":
		if strings.EqualFold(subState, "auto-restart") {
			return systemdUnitStatus{
				state:        agentaddon.StateUnhealthy,
				pid:          pid,
				restartCount: restartCount,
				lastError:    systemdFailedUnitError(result, execMainStatus),
			}
		}
		return systemdUnitStatus{state: agentaddon.StateStarting, pid: pid, restartCount: restartCount}
	case "deactivating", "reloading":
		return systemdUnitStatus{state: agentaddon.StateRestarting, pid: pid, restartCount: restartCount}
	case systemdUnitFailed:
		if result == systemdResultStartLimitHit {
			return systemdUnitStatus{
				state:        agentaddon.StateCircuitOpen,
				pid:          pid,
				restartCount: restartCount,
				lastError:    systemdStartLimitError(execMainStatus),
			}
		}
		return systemdUnitStatus{
			state:        agentaddon.StateUnhealthy,
			pid:          pid,
			restartCount: restartCount,
			lastError:    systemdFailedUnitError(result, execMainStatus),
		}
	default:
		return systemdUnitStatus{state: agentaddon.StateStopped, pid: pid, restartCount: restartCount}
	}
}

func systemdFailedUnitError(result, execMainStatus string) string {
	detail := "systemd unit failed"
	if result != "" && result != systemdUnitFailed {
		detail += ": result=" + result
	}
	if execMainStatus != "" && execMainStatus != "0" {
		if strings.Contains(detail, "result=") {
			detail += " status=" + execMainStatus
		} else {
			detail += ": status=" + execMainStatus
		}
	}

	return detail
}

// systemdStartLimitError explains a unit systemd stopped restarting. The agent
// holds it stopped until the assignment changes, so the message says so.
func systemdStartLimitError(execMainStatus string) string {
	detail := "systemd stopped restarting the unit after hitting its start limit"
	if execMainStatus != "" && execMainStatus != "0" {
		detail += ": status=" + execMainStatus
	}

	return detail + "; waiting for a changed assignment"
}

func finiteSystemdTimerNext(value string) bool {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "0", "infinity", "n/a":
		return false
	default:
		return true
	}
}

func hasHealthyNetprobeSidecar(sidecars []*proto.SidecarStatus) bool {
	for _, status := range sidecars {
		if status == nil {
			continue
		}
		if !strings.EqualFold(status.GetName(), "netprobe") {
			continue
		}
		// Degraded is a running netprobe that reported a host-side gap (for
		// example an absent capture interface); its services still answer.
		if state := sidecar.State(status.GetState()); state == sidecar.StateRunning || state == sidecar.StateDegraded {
			return true
		}
	}

	return false
}

func containsCapability(capabilities []string, capability string) bool {
	for _, candidate := range capabilities {
		if candidate == capability {
			return true
		}
	}

	return false
}

func remoteAccessRDPCapabilityEnabled(cfg *ServerConfig) bool {
	return remoteAccessRDPCapabilityEnabledAtPath(cfg, remoteAccessRDPAdapterPathFromConfig(cfg))
}

func remoteAccessRDPCapabilityEnabledAtPath(cfg *ServerConfig, adapterPath string) bool {
	if cfg == nil || cfg.RemoteAccessRDPEnabled == nil || !*cfg.RemoteAccessRDPEnabled {
		return false
	}

	return remoteaccess.RDPAdapterReady(adapterPath)
}

func remoteAccessRDPAdapterPathFromConfig(cfg *ServerConfig) string {
	if cfg == nil {
		return ""
	}

	return strings.TrimSpace(cfg.RemoteAccessRDPAdapterPath)
}
