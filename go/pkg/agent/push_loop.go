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

// Package agent pkg/agent/push_loop.go
package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
	"github.com/carverauto/serviceradar/go/pkg/agent/remoteaccess"
	agentgateway "github.com/carverauto/serviceradar/go/pkg/agentgateway"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
	srgrpc "github.com/carverauto/serviceradar/go/pkg/grpc"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/models"
	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	"github.com/carverauto/serviceradar/proto"
)

// Version is set at build time via -ldflags
//
//nolint:gochecknoglobals // Required for build-time ldflags injection
var Version = "dev"

var (
	errSweepMissingHosts    = errors.New("sweep data missing hosts field")
	errSweepHostsNotArray   = errors.New("hosts field is not an array")
	errJSONPayloadTooLarge  = errors.New("json payload exceeds limit")
	errPluginEmptyPayload   = errors.New("plugin payload empty")
	errPluginMissingStatus  = errors.New("plugin status missing")
	errPluginInvalidStatus  = errors.New("plugin status invalid")
	errPluginMissingSummary = errors.New("plugin summary missing")
)

type limitedJSONBuffer struct {
	bytes.Buffer
	limit int
}

func (b *limitedJSONBuffer) Write(p []byte) (int, error) {
	if b.limit > 0 && b.Len()+len(p) > b.limit {
		remaining := b.limit - b.Len()
		if remaining > 0 {
			_, _ = b.Buffer.Write(p[:remaining])
		}

		return 0, fmt.Errorf("%w: limit=%d", errJSONPayloadTooLarge, b.limit)
	}

	return b.Buffer.Write(p)
}

func marshalJSONLimited(v any, limit int) ([]byte, error) {
	buf := &limitedJSONBuffer{limit: limit}
	enc := json.NewEncoder(buf)

	if err := enc.Encode(v); err != nil {
		return nil, err
	}

	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

// PushLoop manages the periodic pushing of agent status to the gateway.
type PushLoop struct {
	server        *Server
	gateway       *agentgateway.GatewayClient
	interval      time.Duration
	logger        logger.Logger
	done          chan struct{}
	stopCh        chan struct{}
	stopOnce      sync.Once
	doneOnce      sync.Once
	configVersion string // Current config version for polling (set only after a fully-successful apply)
	// lastAttemptedConfigVersion is the most recent version that ran through the full apply
	// pipeline, even if it did not commit (a transient section deferred). It lets a resend of
	// the SAME still-uncommitted version skip the idempotent heavy re-apply while the
	// deferrable sections keep retrying (fj #4301).
	lastAttemptedConfigVersion string
	configPollInterval         time.Duration // How often to poll for config updates
	enrolled                   bool          // Whether we've successfully enrolled
	started                    bool          // Whether Start has been invoked
	enrollMu                   sync.Mutex
	enrollInFlight             bool
	reconnectMu                sync.Mutex
	reconnectInFlight          bool
	reconnectWG                sync.WaitGroup
	sweepResultsSeq            string
	icmpChecks                 map[string]*icmpCheckConfig
	icmpLastRun                map[string]time.Time
	icmpMu                     sync.RWMutex
	statusDebounce             time.Duration
	statusHeartbeat            time.Duration
	statusDebounceConfigured   bool
	statusHeartbeatConfigured  bool
	lastStatusPush             time.Time
	lastStatusSignature        string
	lastGatewayPush            time.Time
	heartbeatWakeCh            chan struct{}
	syncRuntime                *SyncRuntime
	mtrState                   *mtrCheckerState
	mtrOnDemandSem             chan struct{}
	mtrBulkJobSem              chan struct{}
	adhocScanSem               chan struct{}
	endpointInventoryFreshSem  chan struct{}
	cameraRelayManager         *cameraRelayManager
	remoteConsoleManager       *remoteConsoleManager
	cameraPTZ                  *cameraPTZManager
	applicationHTTPMu          sync.Mutex
	applicationHTTPSessions    map[string]*remoteaccess.ApplicationHTTPAdapter
	applicationHTTPRequests    map[string]map[string]*applicationHTTPRequestState
	tcpMu                      sync.Mutex
	tcpSessions                map[string]*remoteaccess.TCPAdapter

	// mtrOnDemandRun runs one on-demand mtr.run trace; nil means runOnDemandMtr.
	mtrOnDemandRun onDemandMtrRunner

	addonLastGoodMu sync.Mutex
	addonLastGood   map[string]agentaddon.Spec // last successfully applied add-on spec, by addon id

	addonDeliveryMu            sync.Mutex
	addonDeliveryFailures      map[string]addonDeliveryFailure // permanent add-on artifact delivery failure, by addon id (drives backoff + status)
	addonApplyFailures         map[string]addonApplyFailure    // latest per-add-on apply/install/delivery failure, by addon id (drives candidate failure status)
	systemdInstallFailures     map[string]string               // permanent systemd install suppression key, by addon id
	systemdUpdaterPathOverride string                          // test-only updater path override; empty uses AgentUpdaterPath()

	configSectionMu       sync.Mutex
	configSectionFailures map[string]configSectionFailure // persistent config-section apply failure, by section name (drives skip + escalate-once + per-section ack)

	edgeSweepSpool *RecordSpool
	// edgeMetricsSpool is the shared bounded bulk lanes. Metric batches,
	// flow-attribution windows, and OTLP relay frames append here while the
	// agent holds the matching standing grant. Nil (the spool did not open)
	// makes each of those producers hold its data as it does without a grant.
	edgeMetricsSpool edgeMetricsAppender
	// edgeTelemetrySpool is the same bounded lane owner, connected for plugin and
	// add-on telemetry; nil when the spool did not open.
	edgeTelemetrySpool edgeMetricsAppender
	// requestEdgeDelivery asks the shared spool to deliver a lane before its next
	// poll; nil when the spool did not open.
	requestEdgeDelivery func(spool.LaneKey)
	// Each telemetry producer's bounded retry queue, oldest first.
	addonTelemetryEdge telemetryEdgeQueue
	// edgePluginResultSpool is the same bounded lane owner, connected for Wasm
	// plugin results; nil when the spool did not open.
	edgePluginResultSpool edgeMetricsAppender
	pluginResultsEdge     pluginResultEdgeQueue
	// edgeDiscoverySpool is the same bounded lane owner, connected for mapper
	// and netprobe discovery, workload identity snapshots, k8s public endpoint
	// snapshots, endpoint inventory scans and bumblebee scans; nil when the
	// spool did not open.
	edgeDiscoverySpool     edgeMetricsAppender
	mapperDevicesEdge      discoveryEdgeQueue
	mapperInterfacesEdge   discoveryEdgeQueue
	mapperTopologyEdge     discoveryEdgeQueue
	netprobeEdge           discoveryEdgeQueue
	workloadIdentityEdge   workloadIdentityEdgeQueue
	k8sPublicEndpointsEdge k8sPublicEndpointsEdgeQueue
	endpointInventoryEdge  endpointInventoryEdgeQueue
	bumblebeeEdge          bumblebeeEdgeState
	edgeRecordTrust        atomic.Pointer[edgerecord.TrustSnapshot]
	edgeOutputGrants       edgeOutputGrants
	edgeSpool              edgeSpoolRuntime
	// Each metric producer's bounded retry queue, oldest first. An entry is either
	// an item no part of which the spool has admitted, or one built record of an
	// item that already has a part in the spool.
	sysmonEdge edgeMetricsQueue[*sysmon.MetricSample]
	snmpEdge   edgeMetricsQueue[snmpMetricResult]
	icmpEdge   edgeMetricsQueue[icmpCheckResult]
	// mtrEdge holds at most one undelivered MTR collection's built trace and
	// metric records while the spool refuses admission; due MTR checks are not
	// collected again until it is empty.
	mtrEdge      mtrEdgePending
	sweepSummary edgeMetricsQueue[map[string]any]
	// netperfEdge holds completed network performance test samples and responder
	// gauges while awaiting a metrics standing grant or spool admission.
	netperfEdge       edgeMetricsQueue[netperfSample]
	netperfFallbackMu sync.Mutex
	netperfFallback   *NetperfService
	// sweepResultsEdge is the records of the unleased sweep results response
	// being spooled, including its final record and, after a permanent spool
	// refusal of a sibling, its cancel record.
	sweepResultsEdge sweepResultsEdgePending
	sweepLeaseMu     sync.Mutex
	sweepLeases      *sweepLeaseStore // installed sweep schedule leases, opened lazily under sweepLeaseMu
	sweepLeaseDir    string           // lease store dir override for tests; empty means defaultSweepLeaseDir()
	sweepLeaseWake   chan struct{}    // wakes the lease executor on install; created under sweepLeaseMu at Start

	// Read only by managed_local_nats_linux.go; unused on other platforms.
	managedLocalNATSRunning atomic.Bool //nolint:unused,nolintlint // used on linux only

	hostNetworkVisibilitySupported func() bool
	systemdUpdaterSupportedFunc    func() systemdUpdaterSupport
	systemdUpdaterProbeMu          sync.Mutex
	systemdUpdaterProbe            systemdUpdaterProbeCache
	addonHost                      systemdAddonHost
	hostInventory                  func() []hostInterface
	hostTLSFingerprints            func() []*proto.HostTlsFingerprint

	// configApplyMu serializes complete config-response transactions across the independent
	// poll/control-stream/enroll goroutines. The lock order is configApplyMu then
	// addonReconcileMu; direct add-on reconciles never acquire configApplyMu.
	configSequence       atomic.Uint64 // allocated before a poll request or on control receipt
	configApplyMu        sync.Mutex
	latestConfigSequence uint64 // highest request/receipt sequence whose apply began; guarded by configApplyMu
	// lastFullConfig is the last full config response applied in this process.
	// NotModified deliveries retry escalated sections from it. Guarded by
	// configApplyMu. Not persisted; a restart receives a fresh full config.
	lastFullConfig *proto.AgentConfigResponse
	// controlSender is the live control stream, so a poll that clears an escalated
	// section can ack that version without waiting for another control push.
	controlSenderMu  sync.Mutex
	controlSender    *controlStreamSender
	addonReconcileMu sync.Mutex

	systemdAddonsMu         sync.Mutex
	systemdUnitsEstablished bool
	installedSystemdAddons  map[string]addonUnitInventory // systemd-supervised addon id -> installed unit record
	installingSystemdAddons map[string]struct{}           // systemd-supervised addon ids with an install in progress
	readSystemdUnitStatus   func(string) systemdUnitStatus

	ephemeralHelpersMu        sync.Mutex
	availableEphemeralHelpers map[string]string // ephemeral-helper addon id -> resolved staged binary path

	workloadIdentityMu       sync.Mutex
	lastWorkloadIdentityFile workloadIdentityFileSignature
	flowAttributionDelivery  flowAttributionDeliveryQueue

	stateMu  sync.RWMutex // Protects interval, configPollInterval, enrolled, configVersion, lastAttemptedConfigVersion, started
	cancelMu sync.Mutex
	cancel   context.CancelFunc
}

// Thread-safe accessors for shared state

// Default intervals
const (
	defaultPushInterval             = 30 * time.Second
	defaultConfigPollInterval       = 60 * time.Second
	defaultEnrollRetryDelay         = 2 * time.Second
	maxEnrollRetryDelay             = 30 * time.Second
	defaultStatusHeartbeatInterval  = 5 * time.Minute
	defaultLivenessHeartbeatTimeout = 10 * time.Second
	rdpAdapterAddonID               = "rdp"
)

func gatewayIDFromClient(gateway *agentgateway.GatewayClient) string {
	if gateway == nil {
		return ""
	}
	return gateway.GetGatewayID()
}

// NewPushLoop creates a new push loop.
func NewPushLoop(server *Server, gateway *agentgateway.GatewayClient, interval time.Duration, log logger.Logger) *PushLoop {
	return newPushLoop(server, gateway, interval, log, systemdAddonHost{
		unitDir:       defaultSystemdUnitDir,
		install:       installStagedAddonSystemdUnitsViaUpdater,
		uninstall:     uninstallAddonSystemdUnitsViaUpdater,
		activeState:   readSystemdUnitActiveState,
		requireSigned: runtime.GOOS != linuxOS,
	})
}

func newPushLoop(server *Server, gateway *agentgateway.GatewayClient, interval time.Duration, log logger.Logger, host systemdAddonHost) *PushLoop {
	if interval <= 0 {
		interval = defaultPushInterval
	}
	configurePluginCredentialBroker(server, gateway)
	configureAutomationLaunchEnvelopeResolver(server, gateway)
	configurePluginArtifactUploader(server)
	debounce, heartbeat := clampStatusIntervals(interval, defaultStatusHeartbeatInterval, interval)
	cameraRelayManager := newCameraRelayManager(gateway, log)
	cameraRelayManager.pluginSourceFactory = func(ctx context.Context, spec cameraRelaySessionSpec) (cameraRelayChunkStream, error) {
		server.mu.RLock()
		pluginManager := server.pluginManager
		server.mu.RUnlock()

		if pluginManager == nil {
			return nil, errCameraRelayPluginUnavailable
		}

		return pluginManager.OpenCameraRelayStream(ctx, spec.PluginAssignmentID, spec)
	}
	if server != nil && server.addonManager != nil {
		cameraRelayManager.digests = server.addonManager
	}
	cameraRelayManager.sourceResolver = func(ctx context.Context, resolver cameraRelaySourceResolver) (string, error) {
		server.mu.RLock()
		pluginManager := server.pluginManager
		server.mu.RUnlock()

		return pluginManager.ResolveCameraSource(ctx, resolver)
	}
	remoteConsoleManager := newRemoteConsoleManagerWithRoute(serverAgentID(server), gatewayIDFromClient(gateway), log)
	remoteConsoleManager.sshOptions = remoteAccessSSHOptions(server)
	remoteConsoleManager.desktopGateway = desktopMediaGatewayFromClient(gateway)
	remoteConsoleManager.opener = func(ctx context.Context, frame *proto.ConsoleFrame) (remoteConsolePTY, error) {
		spec, err := decodeProxmoxConsoleOpenPayload(frame)
		if err != nil {
			return nil, err
		}

		server.mu.RLock()
		pluginManager := server.pluginManager
		server.mu.RUnlock()

		if pluginManager == nil {
			return nil, errRemoteConsoleBridgeUnavailable
		}

		return pluginManager.OpenProxmoxConsoleStream(ctx, spec)
	}

	pushLoop := &PushLoop{
		server:                         server,
		gateway:                        gateway,
		interval:                       interval,
		logger:                         log,
		done:                           make(chan struct{}),
		stopCh:                         make(chan struct{}),
		heartbeatWakeCh:                make(chan struct{}, 1),
		configPollInterval:             defaultConfigPollInterval,
		icmpChecks:                     make(map[string]*icmpCheckConfig),
		icmpLastRun:                    make(map[string]time.Time),
		statusDebounce:                 debounce,
		statusHeartbeat:                heartbeat,
		syncRuntime:                    NewSyncRuntime(server, log),
		mtrState:                       newMtrCheckerState(),
		mtrOnDemandSem:                 make(chan struct{}, defaultMaxConcurrentOnDemandMtr),
		mtrBulkJobSem:                  make(chan struct{}, 1),
		adhocScanSem:                   make(chan struct{}, defaultMaxConcurrentAdhocScans),
		endpointInventoryFreshSem:      make(chan struct{}, 1),
		cameraRelayManager:             cameraRelayManager,
		remoteConsoleManager:           remoteConsoleManager,
		cameraPTZ:                      newServerCameraPTZManager(server, log),
		readSystemdUnitStatus:          readSystemdUnitStatusDefault,
		hostNetworkVisibilitySupported: runtimeSupportsHostNetworkVisibility,
		addonHost:                      host,
		hostInventory:                  defaultHostInventory,
		hostTLSFingerprints:            defaultHostTLSFingerprints,
	}
	remoteConsoleManager.desktopAdapter = desktopRDPHelperAdapter{HelperPathResolver: pushLoop.remoteAccessRDPAdapterPath}

	// The add-on OTLP relay pumps are registered with the add-on manager at
	// server construction, before the push loop exists; hand them the edge
	// spool target now that it does.
	if server != nil {
		bindAddonRelayEdges(server, pushLoop)
		pushLoop.ensureNetperfService()
	}

	// Take already-leased groups off their local ticker before the server
	// starts its services, so a restart never double-runs a leased group.
	pushLoop.markInstalledSweepLeasesDriven()

	return pushLoop
}

func configureAutomationLaunchEnvelopeResolver(server *Server, gateway *agentgateway.GatewayClient) {
	if server == nil || gateway == nil {
		return
	}

	resolver := newControlPlaneAutomationLaunchEnvelopeResolver(gateway, serverAgentID(server))
	if resolver == nil {
		return
	}

	server.mu.RLock()
	pluginManager := server.pluginManager
	server.mu.RUnlock()

	server.mu.Lock()
	server.launchEnvelopes = resolver
	server.mu.Unlock()

	if pluginManager != nil {
		pluginManager.SetAWXCallbackCredentialEnvelopeResolver(resolver)
	}
}

func configurePluginArtifactUploader(server *Server) {
	if server == nil || server.config == nil {
		return
	}

	uploader, err := newGatewayPluginArtifactUploader(server.config.GatewaySecurity, server.logger)
	if err != nil {
		if server.logger != nil {
			server.logger.Warn().Err(err).Msg("Wasm plugin artifact staging unavailable")
		}
		return
	}

	server.mu.RLock()
	pluginManager := server.pluginManager
	server.mu.RUnlock()

	server.mu.Lock()
	server.artifactUploader = uploader
	server.mu.Unlock()

	if pluginManager != nil {
		pluginManager.SetArtifactUploader(uploader)
	}
}

func configurePluginCredentialBroker(server *Server, gateway *agentgateway.GatewayClient) {
	if server == nil || gateway == nil {
		return
	}

	resolver := newControlPlaneCredentialBrokerResolver(gateway, serverAgentID(server))
	if resolver == nil {
		return
	}

	server.mu.RLock()
	pluginManager := server.pluginManager
	addonManager := server.addonManager
	server.mu.RUnlock()

	server.mu.Lock()
	server.credentialBroker = resolver
	server.mu.Unlock()

	if pluginManager != nil {
		pluginManager.SetCredentialBroker(resolver)
	}
	if addonManager != nil {
		addonManager.SetCredentialResolver(resolver)
	}
}

type gatewayDesktopMediaClient struct {
	gateway *agentgateway.GatewayClient
}

func desktopMediaGatewayFromClient(gateway *agentgateway.GatewayClient) desktopMediaGateway {
	if gateway == nil {
		return nil
	}

	return gatewayDesktopMediaClient{gateway: gateway}
}

func (g gatewayDesktopMediaClient) OpenDesktopMediaSession(
	ctx context.Context,
	req *proto.OpenDesktopMediaSessionRequest,
) (*proto.OpenDesktopMediaSessionResponse, error) {
	return g.gateway.OpenDesktopMediaSession(ctx, req)
}

func (g gatewayDesktopMediaClient) StreamDesktopMedia(ctx context.Context) (desktopMediaStream, error) {
	return g.gateway.StreamDesktopMedia(ctx)
}

func (g gatewayDesktopMediaClient) CloseDesktopMediaSession(
	ctx context.Context,
	req *proto.CloseDesktopMediaSessionRequest,
) (*proto.CloseDesktopMediaSessionResponse, error) {
	return g.gateway.CloseDesktopMediaSession(ctx, req)
}

func remoteAccessRDPAdapterPath(server *Server) string {
	if server == nil || server.config == nil {
		return ""
	}

	server.mu.RLock()
	defer server.mu.RUnlock()

	return strings.TrimSpace(server.config.RemoteAccessRDPAdapterPath)
}

func (p *PushLoop) remoteAccessRDPAdapterPath() string {
	if p != nil {
		if path, ok := p.EphemeralHelperPath(rdpAdapterAddonID); ok && strings.TrimSpace(path) != "" {
			return path
		}
	}
	if p == nil {
		return ""
	}

	return remoteAccessRDPAdapterPath(p.server)
}

// remoteAccessSSHOptions is how every remote console manager the push loop
// builds opens SSH: against the configured known_hosts file, pinning through
// the server's known-hosts store.
func remoteAccessSSHOptions(server *Server) remoteaccess.SSHOpenOptions {
	if server == nil {
		return remoteaccess.SSHOpenOptions{}
	}

	return remoteaccess.SSHOpenOptions{
		KnownHostsPath: remoteAccessKnownHostsFile(server),
		KnownHosts:     &server.knownHosts,
	}
}

func remoteAccessKnownHostsFile(server *Server) string {
	if server == nil || server.config == nil {
		return ""
	}

	server.mu.RLock()
	defer server.mu.RUnlock()

	return strings.TrimSpace(server.config.RemoteAccessKnownHostsFile)
}

// Start begins the push loop. It runs until the context is cancelled or Stop is called.
func (p *PushLoop) Start(ctx context.Context) error {
	// Ensure done is closed when Start exits (only once)
	defer p.doneOnce.Do(func() { close(p.done) })

	// Runs before done closes, while the plugins are still loaded.
	defer p.cameraPTZ.Shutdown()
	p.cameraPTZ.Recover()

	runCtx, cancel := context.WithCancel(ctx)
	p.cancelMu.Lock()
	p.cancel = cancel
	p.cancelMu.Unlock()
	hbDone := make(chan struct{})
	hbStarted := false
	defer func() {
		cancel()
		if hbStarted {
			<-hbDone
		}
		p.reconnectWG.Wait()
	}()

	p.stateMu.Lock()
	p.started = true
	p.stateMu.Unlock()

	p.logger.Info().Dur("interval", p.getInterval()).Msg("Starting push loop")

	// Initial connection and enrollment attempt
	if p.gateway != nil {
		if err := p.gateway.Connect(runCtx); err != nil {
			p.logger.Warn().Err(err).Msg("Initial gateway connection failed, will retry")
		} else {
			// Connected, try to enroll
			p.enroll(runCtx)
		}
	}

	if p.syncRuntime != nil {
		p.syncRuntime.SetContext(runCtx)
	}

	// The lease executor runs leased slots from the local clock whether or
	// not the gateway is reachable, so it starts before connection state
	// matters.
	p.startSweepLeaseExecutor(runCtx)
	if netperfSvc := p.ensureNetperfService(); netperfSvc != nil {
		if err := netperfSvc.Start(runCtx); err != nil {
			p.logger.Warn().Err(err).Msg("Failed to start embedded netperf service")
		}
	}

	// Start config polling and independent liveness heartbeat in separate goroutines.
	hbStarted = true
	go func() {
		defer close(hbDone)
		p.heartbeatLoop(runCtx)
	}()
	go p.configPollLoop(runCtx)
	go p.superviseControlStreamLoop(runCtx)
	go p.monitorReleaseActivation(runCtx)
	go p.certificateRenewalLoop(runCtx)
	go p.managedCertificatePolicyLoop(runCtx)
	p.startManagedLocalNATS(runCtx)
	if len(endpointinventory.PlatformSources(runtime.GOOS)) > 0 {
		go p.endpointInventoryScanLoop(runCtx)
	}

	// Use a resettable timer so updated intervals take effect
	timer := time.NewTimer(0) // fire immediately for first tick
	defer timer.Stop()

	for {
		select {
		case <-runCtx.Done():
			p.logger.Info().Msg("Push loop stopping due to context cancellation")
			return runCtx.Err()

		case <-p.stopCh:
			p.logger.Info().Msg("Push loop stopping due to Stop()")
			return context.Canceled

		case <-timer.C:
			pushStart := time.Now()
			p.pushStatus(runCtx)
			if pushElapsed, interval := time.Since(pushStart), p.getInterval(); interval > 0 && pushElapsed > interval {
				p.logger.Warn().
					Dur("push_duration", pushElapsed).
					Dur("interval", interval).
					Dur("push_lag", pushElapsed-interval).
					Msg("Push cycle exceeded heartbeat interval; push path is lagging")
			}
			timer.Reset(p.getInterval())
		}
	}
}

// Stop signals the push loop to stop and waits for it to exit.
// Closes done channel if Start() was never called to prevent deadlock.
func (p *PushLoop) Stop(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}

	p.stopOnce.Do(func() { close(p.stopCh) })
	p.cancelMu.Lock()
	if p.cancel != nil {
		p.cancel()
	}
	p.cancelMu.Unlock()

	if svc := p.netperfService(); svc != nil {
		_ = svc.Stop(ctx)
	}

	p.stateMu.RLock()
	started := p.started
	p.stateMu.RUnlock()
	if !started {
		p.doneOnce.Do(func() { close(p.done) })
		return nil
	}
	select {
	case <-p.done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// pushStatus collects status from all services, pushes status updates when the
// gateway is connected and enrolled, and runs every local spool-writing
// producer so checks and metrics keep recording while the gateway is unreachable.
func (p *PushLoop) pushStatus(ctx context.Context) {
	gatewayReady := p.gateway != nil && p.gateway.IsConnected() && p.isEnrolled()
	if !gatewayReady && p.gateway != nil {
		if !p.gateway.IsConnected() && p.isEnrolled() {
			// Reconnection always requires a fresh Hello/enrollment.
			p.setEnrolled(false)
		}
		p.triggerConnectionAndEnrollment(ctx)
		p.logger.Debug().Msg("Gateway unavailable or not enrolled; skipping gateway status push while running local checks")
	}

	// Status summaries go out on the status push when connected and enrolled;
	// every durable data family is appended to the edge spool by its producer below.
	statuses, mapperReportAcks := p.collectAllStatusesWithMapperAcks(ctx)
	if gatewayReady && len(statuses) > 0 {
		now := time.Now()
		decision := p.evaluateStatusPush(statuses, now)
		if decision.shouldPush {
			if p.pushRegularStatuses(ctx, statuses, decision.reason) {
				p.recordStatusPush(decision.signature, now)
				p.ackMapperRunReports(mapperReportAcks)
			}
		} else {
			p.logger.Debug().Msg("Status unchanged; skipping status push")
		}
	}

	p.pushSysmonMetrics()
	p.pushICMPResults(ctx)
	p.pushMtrResults(ctx)
	p.pushNetperfMetrics()
	p.pushSweepResults(ctx)
	p.pushMapperResults()
	p.pushMapperInterfaces()
	p.pushMapperTopology()
	p.pushSNMPMetrics(ctx)
	p.pushNetprobeResults()
	p.pushFlowAttribution()
	p.pushWorkloadIdentity()
	p.pushPluginResults()
	if gatewayReady && p.gateway.IsConnected() && p.isEnrolled() {
		p.pushPluginTelemetry(ctx)
	}
	p.pushAddonTelemetry()
}

func (p *PushLoop) netperfService() *NetperfService {
	if p == nil {
		return nil
	}
	if p.server != nil {
		p.server.mu.RLock()
		svc := p.server.netperfService
		p.server.mu.RUnlock()
		if svc != nil {
			return svc
		}
	}
	p.netperfFallbackMu.Lock()
	defer p.netperfFallbackMu.Unlock()
	return p.netperfFallback
}

func (p *PushLoop) ensureNetperfService() *NetperfService {
	if p == nil {
		return nil
	}
	if svc := p.netperfService(); svc != nil {
		return svc
	}

	var agentID, partition string
	if p.server != nil {
		p.server.mu.RLock()
		if p.server.config != nil {
			agentID = p.server.config.AgentID
			partition = p.server.config.Partition
		}
		p.server.mu.RUnlock()
	}

	svc := NewNetperfService(NetperfServiceConfig{
		AgentID:       agentID,
		PartitionID:   partition,
		Logger:        p.logger,
		TrustSnapshot: p.EdgeRecordTrustSnapshot,
		SecurityConfig: func() *models.SecurityConfig {
			if p.server == nil {
				return nil
			}
			p.server.mu.RLock()
			defer p.server.mu.RUnlock()
			if p.server.config == nil {
				return nil
			}
			if p.server.config.GatewaySecurity != nil {
				return p.server.config.GatewaySecurity
			}
			return p.server.config.Security
		},
		MTLSProvider: func() *srgrpc.MTLSProvider {
			if p.gateway == nil {
				return nil
			}
			return p.gateway.MTLSProvider()
		},
	})

	if p.server != nil {
		p.server.mu.Lock()
		if p.server.netperfService == nil {
			p.server.netperfService = svc
		} else {
			svc = p.server.netperfService
		}
		p.server.mu.Unlock()
		return svc
	}

	p.netperfFallbackMu.Lock()
	if p.netperfFallback == nil {
		p.netperfFallback = svc
	} else {
		svc = p.netperfFallback
	}
	p.netperfFallbackMu.Unlock()
	return svc
}

// getSourceIP attempts to determine the source IP of this agent.
//
// host_ip in agent.json is a bootstrap pin written at onboard time. If that
// address is still on a local interface, keep it (multi-homed / NAT pin).
// If the host moved and the pin is gone, ignore it and re-detect so Hello
// can update the existing agent device instead of leaving a stale IP.
func (p *PushLoop) getSourceIP() string {
	p.server.mu.RLock()
	configured := ""
	if p.server.config != nil {
		configured = p.server.config.HostIP
	}
	p.server.mu.RUnlock()

	inventory := p.hostInventory
	if inventory == nil {
		inventory = defaultHostInventory
	}

	selected := selectSourceIPFromInterfaces(configured, inventory())
	if configured = strings.TrimSpace(configured); configured != "" && selected != "" && selected != configured {
		p.logger.Info().
			Str("configured_host_ip", configured).
			Str("detected_host_ip", selected).
			Msg("Ignoring stale host_ip; using live interface address")
	}
	return selected
}

func selectSourceIP(configured string, localIPs []net.IP) string {
	configured = strings.TrimSpace(configured)
	if configured != "" && localIPsContain(localIPs, configured) {
		return configured
	}
	if detected := preferLocalSourceIP(localIPs); detected != "" {
		return detected
	}
	return configured
}

func localSourceIPs() ([]net.IP, error) {
	if _, err := net.Interfaces(); err != nil {
		return nil, err
	}

	return candidateSourceIPsFromInterfaces(defaultHostInventory()), nil
}

func preferLocalSourceIP(localIPs []net.IP) string {
	var publicIPv4, ipv6 string

	for _, ip := range localIPs {
		if ip4 := ip.To4(); ip4 != nil {
			if isDockerDefaultBridgeIP(ip4) {
				continue
			}
			if ip4.IsPrivate() {
				return ip4.String()
			}
			if publicIPv4 == "" && ip4.IsGlobalUnicast() {
				publicIPv4 = ip4.String()
			}
			continue
		}
		if ipv6 == "" && ip.IsGlobalUnicast() {
			ipv6 = ip.String()
		}
	}

	if publicIPv4 != "" {
		return publicIPv4
	}
	return ipv6
}

func localIPsContain(localIPs []net.IP, candidate string) bool {
	parsed := net.ParseIP(candidate)
	if parsed == nil {
		return false
	}
	for _, ip := range localIPs {
		if ip.Equal(parsed) {
			return true
		}
	}
	return false
}
