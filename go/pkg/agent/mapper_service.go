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
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/mapper"
	"github.com/carverauto/serviceradar/go/pkg/models"
)

var (
	errMapperConfigRequired    = errors.New("mapper config required")
	errMapperEngineNotRunning  = errors.New("mapper engine not initialized")
	errMapperUpdateUnsupported = errors.New("mapper UpdateConfig is not supported")
	errMapperRunUnsupported    = errors.New("mapper run_now not supported")
	errMapperConfigChanged     = errors.New("mapper configuration changed before the run started, retry the run")
)

// MapperService wraps the mapper discovery engine for embedded agent use.
type MapperService struct {
	mu           sync.RWMutex
	logger       logger.Logger
	config       *mapper.Config
	engine       mapper.Mapper
	publisher    *MapperResultPublisher
	configHash   string
	engineCtx    context.Context
	engineCancel context.CancelFunc
}

func NewMapperService(cfg *mapper.Config, log logger.Logger) (*MapperService, error) {
	if cfg == nil {
		return nil, errMapperConfigRequired
	}

	publisher := NewMapperResultPublisher()
	engine, err := mapper.NewDiscoveryEngine(cfg, publisher, log)
	if err != nil {
		return nil, err
	}

	return &MapperService{
		logger:    log,
		config:    cfg,
		engine:    engine,
		publisher: publisher,
	}, nil
}

func (s *MapperService) Start(ctx context.Context) error {
	s.mu.RLock()
	engine := s.engine
	s.mu.RUnlock()

	if engine == nil {
		return errMapperEngineNotRunning
	}

	return engine.Start(ctx)
}

func (s *MapperService) Stop(ctx context.Context) error {
	s.mu.Lock()
	engine := s.engine
	engineCancel := s.engineCancel
	s.clearEngineLocked()
	s.mu.Unlock()

	if engine == nil {
		return nil
	}

	// Cancel the engine context to signal workers to stop
	if engineCancel != nil {
		engineCancel()
	}

	return engine.Stop(ctx)
}

// clearEngineLocked forgets a stopped engine, so that it is neither stopped
// again nor refreshed, and the next configuration starts a new one.
func (s *MapperService) clearEngineLocked() {
	s.engine = nil
	s.engineCancel = nil
	s.configHash = ""
}

func (*MapperService) Name() string {
	return "network_mapper"
}

func (s *MapperService) UpdateConfig(cfg *models.Config) error {
	if cfg == nil {
		return errMapperConfigRequired
	}

	return errMapperUpdateUnsupported
}

func (s *MapperService) ApplyMapperConfig(cfg *mapper.Config, hash string) error {
	if cfg == nil {
		return errMapperConfigRequired
	}

	return s.applyConfigWithHash(cfg, hash)
}

func (s *MapperService) applyConfigWithHash(cfg *mapper.Config, hash string) error {
	if cfg == nil {
		return errMapperConfigRequired
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if s.configHash != "" && hash != "" && s.configHash == hash {
		return nil
	}

	// Restarting the engine would run every enabled job again and reset its timer.
	if s.engineCancel != nil {
		refresher, ok := s.engine.(interface {
			RefreshTargetCredentials(*mapper.Config) bool
		})
		if ok && refresher.RefreshTargetCredentials(cfg) {
			s.config = cfg
			s.configHash = hash

			return nil
		}
	}

	// Stop existing engine and cancel its context
	if s.engine != nil {
		stopCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		_ = s.engine.Stop(stopCtx)
		cancel()
	}

	if s.engineCancel != nil {
		s.engineCancel()
	}
	s.clearEngineLocked()

	publisher := NewMapperResultPublisher()
	engine, err := mapper.NewDiscoveryEngine(cfg, publisher, s.logger)
	if err != nil {
		return err
	}

	// Create a long-lived context for the engine that won't be canceled
	// when this function returns. It will only be canceled when Stop is called
	// or when a new config is applied.
	engineCtx, engineCancel := context.WithCancel(context.Background())

	if err := engine.Start(engineCtx); err != nil {
		engineCancel()
		return err
	}

	s.config = cfg
	s.engine = engine
	s.publisher = publisher
	s.engineCtx = engineCtx
	s.engineCancel = engineCancel
	if hash != "" {
		s.configHash = hash
	}

	return nil
}

func (s *MapperService) GetConfigHash() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.configHash
}

func (s *MapperService) RunScheduledJob(ctx context.Context, jobName string) (string, error) {
	s.mu.RLock()
	engine := s.engine
	s.mu.RUnlock()

	if engine == nil {
		return "", errMapperEngineNotRunning
	}

	runner, ok := engine.(interface {
		RunScheduledJob(context.Context, string) (string, error)
	})
	if !ok {
		return "", errMapperRunUnsupported
	}

	return runner.RunScheduledJob(ctx, jobName)
}

// RunScheduledJobWithSeeds starts a job with an override seed set. A non-empty
// configHash names the configuration the seeds were resolved with, and the run
// is refused when another one is active. The lock is held until the engine has
// taken its run parameters, so a later configuration cannot alter them.
func (s *MapperService) RunScheduledJobWithSeeds(
	ctx context.Context, jobName string, seeds []string, configHash string,
) (string, error) {
	return s.RunScheduledJobWithTrigger(ctx, jobName, seeds, configHash, "")
}

// RunScheduledJobWithTrigger starts a job with optional override seeds and
// trigger_source metadata while holding the service lock until parameters are copied.
func (s *MapperService) RunScheduledJobWithTrigger(
	ctx context.Context, jobName string, seeds []string, configHash string, triggerSource string,
) (string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	if s.engine == nil {
		return "", errMapperEngineNotRunning
	}

	if configHash != "" && configHash != s.configHash {
		return "", errMapperConfigChanged
	}

	var optionsOverride map[string]string
	if trimmed := strings.TrimSpace(triggerSource); trimmed != "" {
		optionsOverride = map[string]string{"trigger_source": trimmed}
	}

	if runner, ok := s.engine.(interface {
		RunScheduledJobWithOptions(context.Context, string, []string, map[string]string) (string, error)
	}); ok {
		return runner.RunScheduledJobWithOptions(ctx, jobName, seeds, optionsOverride)
	}

	if len(seeds) > 0 {
		runner, ok := s.engine.(interface {
			RunScheduledJobWithSeeds(context.Context, string, []string) (string, error)
		})
		if !ok {
			return "", errMapperRunUnsupported
		}

		return runner.RunScheduledJobWithSeeds(ctx, jobName, seeds)
	}

	runner, ok := s.engine.(interface {
		RunScheduledJob(context.Context, string) (string, error)
	})
	if !ok {
		return "", errMapperRunUnsupported
	}

	return runner.RunScheduledJob(ctx, jobName)
}

func (s *MapperService) PeekRunReports() []*mapper.RunReport {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil
	}

	return publisher.PeekRunReports()
}

func (s *MapperService) AckRunReports(acked []RunReportAck) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return
	}

	publisher.AckRunReports(acked)
}

func (s *MapperService) PeekL2Snapshots() []*mapper.L2InventorySnapshot {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil
	}

	return publisher.PeekL2Snapshots()
}

func (s *MapperService) AckL2Snapshots(acked []SnapshotAck) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return
	}

	publisher.AckL2Snapshots(acked)
}

func (s *MapperService) PeekRoutingSnapshots() []*mapper.RoutingSnapshot {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil
	}

	return publisher.PeekRoutingSnapshots()
}

func (s *MapperService) AckRoutingSnapshots(acked []SnapshotAck) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return
	}

	publisher.AckRoutingSnapshots(acked)
}

func (s *MapperService) DrainResults(max int) ([]map[string]interface{}, bool) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil, false
	}

	return publisher.Drain(max)
}

func (s *MapperService) DrainInterfaces(max int) ([]map[string]interface{}, bool) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil, false
	}

	return publisher.DrainInterfaces(max)
}

func (s *MapperService) DrainTopology(max int) ([]map[string]interface{}, bool) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil, false
	}

	return publisher.DrainTopology(max)
}

func (s *MapperService) DrainHardwareTelemetry(max int) ([]mapper.HardwareMetricEnvelope, bool) {
	s.mu.RLock()
	publisher := s.publisher
	s.mu.RUnlock()

	if publisher == nil {
		return nil, false
	}

	return publisher.DrainHardwareTelemetry(max)
}

// RunReportAck identifies a specific mapper run report delivered to the gateway.
type RunReportAck struct {
	JobID       string
	DiscoveryID string
}

// SnapshotAck identifies a specific per-device L2 or routing snapshot delivered to the gateway.
type SnapshotAck struct {
	DeviceUID  string
	Generation int64
}

// MapperResultPublisher buffers discovered devices for push-based ingestion.
type MapperResultPublisher struct {
	mu                sync.Mutex
	results           []map[string]interface{}
	ifaces            []map[string]interface{}
	links             []map[string]interface{}
	hardwareTelemetry []mapper.HardwareMetricEnvelope
	runReports        map[string]*mapper.RunReport
	l2Snapshots       map[string]*mapper.L2InventorySnapshot
	routingSnapshots  map[string]*mapper.RoutingSnapshot
	seq               uint64
}

func NewMapperResultPublisher() *MapperResultPublisher {
	return &MapperResultPublisher{
		results:           make([]map[string]interface{}, 0, 256),
		ifaces:            make([]map[string]interface{}, 0, 256),
		links:             make([]map[string]interface{}, 0, 256),
		hardwareTelemetry: make([]mapper.HardwareMetricEnvelope, 0, 256),
		runReports:        make(map[string]*mapper.RunReport),
		l2Snapshots:       make(map[string]*mapper.L2InventorySnapshot),
		routingSnapshots:  make(map[string]*mapper.RoutingSnapshot),
	}
}

func (p *MapperResultPublisher) PublishDevice(_ context.Context, device *mapper.DiscoveredDevice) error {
	if device == nil {
		return nil
	}

	update := map[string]interface{}{
		"device_id":        device.DeviceID,
		"ip":               device.IP,
		"source":           models.DiscoverySourceMapper,
		"timestamp":        time.Now().UTC().Format(time.RFC3339Nano),
		"is_available":     true,
		"metadata":         buildMapperDeviceMetadata(device),
		"snmp_fingerprint": buildMapperSNMPFingerprint(device.SNMPFingerprint),
	}

	if device.Hostname != "" {
		update["hostname"] = device.Hostname
	}
	if device.MAC != "" {
		update["mac"] = device.MAC
	}
	if device.Uptime > 0 {
		uptimeSecs := device.Uptime
		if device.SNMPFingerprint != nil || device.SysObjectID != "" {
			uptimeSecs = device.Uptime / 100
		}
		update["uptime_seconds"] = uptimeSecs
	}

	p.mu.Lock()
	p.results = append(p.results, update)
	p.seq++
	p.mu.Unlock()

	return nil
}

func (p *MapperResultPublisher) PublishInterface(_ context.Context, iface *mapper.DiscoveredInterface) error {
	if iface == nil {
		return nil
	}

	update := map[string]interface{}{
		"device_id":         iface.DeviceID,
		"device_ip":         iface.DeviceIP,
		"if_index":          iface.IfIndex,
		"if_name":           iface.IfName,
		"if_descr":          iface.IfDescr,
		"if_alias":          iface.IfAlias,
		"if_speed":          iface.IfSpeed,
		"if_phys_address":   iface.IfPhysAddress,
		"ip_addresses":      iface.IPAddresses,
		"if_admin_status":   iface.IfAdminStatus,
		"if_oper_status":    iface.IfOperStatus,
		"if_type":           iface.IfType,
		"metadata":          iface.Metadata,
		"available_metrics": iface.AvailableMetrics,
		"timestamp":         time.Now().UTC().Format(time.RFC3339Nano),
	}

	p.mu.Lock()
	p.ifaces = append(p.ifaces, update)
	p.seq++
	p.mu.Unlock()

	return nil
}

func (p *MapperResultPublisher) PublishTopologyLink(_ context.Context, link *mapper.TopologyLink) error {
	if link == nil {
		return nil
	}
	if mapperTopologyLinkIsCandidateOnly(link.Metadata) {
		return nil
	}

	identity := mapper.NormalizeTopologyLinkNeighborIdentity(link)
	neighborMgmtAddr := link.NeighborMgmtAddr
	if neighborMgmtAddr == "" && identity != nil {
		neighborMgmtAddr = identity.ManagementIP
	}

	update := map[string]interface{}{
		"protocol":             link.Protocol,
		"local_device_ip":      link.LocalDeviceIP,
		"local_device_id":      link.LocalDeviceID,
		"local_if_index":       link.LocalIfIndex,
		"local_if_name":        link.LocalIfName,
		"neighbor_chassis_id":  link.NeighborChassisID,
		"neighbor_port_id":     link.NeighborPortID,
		"neighbor_port_descr":  link.NeighborPortDescr,
		"neighbor_system_name": link.NeighborSystemName,
		"neighbor_mgmt_addr":   neighborMgmtAddr,
		"metadata":             link.Metadata,
		"timestamp":            time.Now().UTC().Format(time.RFC3339Nano),
	}
	if identityPayload := buildNeighborIdentityPayload(identity); len(identityPayload) > 0 {
		update["neighbor_identity"] = identityPayload
	}

	p.mu.Lock()
	p.links = append(p.links, update)
	p.seq++
	p.mu.Unlock()

	return nil
}

func runReportKey(jobID string, sweep bool) string {
	if sweep {
		return jobID + "\x00sweep"
	}
	return jobID
}

// PublishRunReport stores the latest run report per mapper job ID and trigger kind
// (sweep vs scheduled/manual) until acknowledged.
func (p *MapperResultPublisher) PublishRunReport(_ context.Context, report *mapper.RunReport) error {
	if report == nil {
		return nil
	}

	jobID := strings.TrimSpace(report.JobID)
	if jobID == "" {
		return nil
	}

	reportCopy := *report
	reportCopy.JobID = jobID

	p.mu.Lock()
	if p.runReports == nil {
		p.runReports = make(map[string]*mapper.RunReport)
	}
	p.runReports[runReportKey(jobID, reportCopy.TriggerSource == "sweep")] = &reportCopy
	p.seq++
	p.mu.Unlock()

	return nil
}

// PeekRunReports returns copies of pending run reports without removing them.
func (p *MapperResultPublisher) PeekRunReports() []*mapper.RunReport {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.runReports) == 0 {
		return nil
	}

	keys := make([]string, 0, len(p.runReports))
	for key := range p.runReports {
		keys = append(keys, key)
	}
	sort.Strings(keys)

	out := make([]*mapper.RunReport, 0, len(keys))
	for _, key := range keys {
		report := p.runReports[key]
		if report == nil {
			continue
		}
		reportCopy := *report
		out = append(out, &reportCopy)
	}

	return out
}

// AckRunReports deletes pending reports whose (JobID, DiscoveryID) match the acked entries.
func (p *MapperResultPublisher) AckRunReports(acked []RunReportAck) {
	if len(acked) == 0 {
		return
	}

	p.mu.Lock()
	defer p.mu.Unlock()

	for _, ack := range acked {
		for _, key := range []string{runReportKey(ack.JobID, false), runReportKey(ack.JobID, true)} {
			cur := p.runReports[key]
			if cur != nil && cur.DiscoveryID == ack.DiscoveryID {
				delete(p.runReports, key)
			}
		}
	}
}

// PublishL2Inventory implements mapper.L2InventoryPublisher, retaining and
// merging bounded L2 switching snapshots per device until acknowledged by PushLoop.
func (p *MapperResultPublisher) PublishL2Inventory(_ context.Context, snapshot *mapper.L2InventorySnapshot) error {
	if snapshot == nil || strings.TrimSpace(snapshot.DeviceUID) == "" {
		return nil
	}

	snapCopy := *snapshot
	p.mu.Lock()
	if p.l2Snapshots == nil {
		p.l2Snapshots = make(map[string]*mapper.L2InventorySnapshot)
	}
	if existing := p.l2Snapshots[snapCopy.DeviceUID]; existing != nil {
		p.l2Snapshots[snapCopy.DeviceUID] = mergeL2Snapshots(existing, &snapCopy)
	} else {
		p.l2Snapshots[snapCopy.DeviceUID] = &snapCopy
	}
	p.seq++
	p.mu.Unlock()

	return nil
}

const l2VLANStatusUnknown = "unknown"

func allL2InventoryTables() []string {
	return []string{"vlans", "stp_ports", "arp_entries", "fdb_entries", "lag_members"}
}

func mergeL2Snapshots(existing, incoming *mapper.L2InventorySnapshot) *mapper.L2InventorySnapshot {
	if existing == nil {
		cp := *incoming
		return &cp
	}
	if incoming == nil {
		cp := *existing
		return &cp
	}

	vlans, vlansPreserved := mergeVLANEntries(existing.VLANs, incoming.VLANs)
	stpPorts, stpPreserved := mergeL2Slice(existing.STPPorts, incoming.STPPorts)
	arpEntries, arpPreserved := mergeL2Slice(existing.ARPEntries, incoming.ARPEntries)
	fdbEntries, fdbPreserved := mergeL2Slice(existing.FDBEntries, incoming.FDBEntries)
	lagMembers, lagPreserved := mergeL2Slice(existing.LAGMembers, incoming.LAGMembers)

	preserved := map[string]bool{
		"vlans":       vlansPreserved,
		"stp_ports":   stpPreserved,
		"arp_entries": arpPreserved,
		"fdb_entries": fdbPreserved,
		"lag_members": lagPreserved,
	}
	incomingSupplied := map[string]bool{
		"vlans":       len(incoming.VLANs) > 0,
		"stp_ports":   len(incoming.STPPorts) > 0,
		"arp_entries": len(incoming.ARPEntries) > 0,
		"fdb_entries": len(incoming.FDBEntries) > 0,
		"lag_members": len(incoming.LAGMembers) > 0,
	}

	truncated := mergeL2Flags(existing.Truncated, incoming.Truncated)
	failedTables := mergeL2Flags(existing.FailedTables, incoming.FailedTables)
	completedTables := mergeL2CompletedTables(existing, incoming, incomingSupplied, preserved, truncated, failedTables)

	generation := incoming.Generation
	if existing.Generation > generation {
		generation = existing.Generation
	}
	observedAt := incoming.ObservedAt
	if existing.ObservedAt.After(observedAt) {
		observedAt = existing.ObservedAt
	}
	targetIP := incoming.TargetIP
	if strings.TrimSpace(targetIP) == "" {
		targetIP = existing.TargetIP
	}

	return &mapper.L2InventorySnapshot{
		DeviceUID:       incoming.DeviceUID,
		TargetIP:        targetIP,
		Generation:      generation,
		ObservedAt:      observedAt,
		Complete:        existing.Complete && incoming.Complete,
		CompletedTables: completedTables,
		Truncated:       truncated,
		FailedTables:    failedTables,
		VLANs:           vlans,
		STPPorts:        stpPorts,
		ARPEntries:      arpEntries,
		FDBEntries:      fdbEntries,
		LAGMembers:      lagMembers,
	}
}

func mergeVLANEntries(existing, incoming []mapper.VLANEntry) ([]mapper.VLANEntry, bool) {
	if len(incoming) == 0 {
		if len(existing) == 0 {
			return nil, false
		}
		cp := make([]mapper.VLANEntry, len(existing))
		copy(cp, existing)
		return cp, true
	}
	if len(existing) == 0 {
		cp := make([]mapper.VLANEntry, len(incoming))
		copy(cp, incoming)
		return cp, false
	}

	byID := make(map[int32]mapper.VLANEntry, len(existing)+len(incoming))
	for _, v := range existing {
		byID[v.VLANID] = v
	}
	for _, v := range incoming {
		prev, ok := byID[v.VLANID]
		if !ok {
			byID[v.VLANID] = v
			continue
		}
		merged := v
		if strings.TrimSpace(merged.Name) == "" {
			merged.Name = prev.Name
		}
		if strings.TrimSpace(merged.Status) == "" || merged.Status == l2VLANStatusUnknown {
			if strings.TrimSpace(prev.Status) != "" {
				merged.Status = prev.Status
			}
		}
		if len(merged.TaggedPorts) == 0 && len(prev.TaggedPorts) > 0 {
			merged.TaggedPorts = append([]string(nil), prev.TaggedPorts...)
		}
		if len(merged.UntaggedPorts) == 0 && len(prev.UntaggedPorts) > 0 {
			merged.UntaggedPorts = append([]string(nil), prev.UntaggedPorts...)
		}
		if merged.UniqueMACs == nil && prev.UniqueMACs != nil {
			mc := *prev.UniqueMACs
			merged.UniqueMACs = &mc
		}
		byID[v.VLANID] = merged
	}

	ids := make([]int32, 0, len(byID))
	for id := range byID {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })

	out := make([]mapper.VLANEntry, 0, len(ids))
	for _, id := range ids {
		out = append(out, byID[id])
	}
	return out, false
}

func mergeL2Slice[T any](existing, incoming []T) ([]T, bool) {
	if len(incoming) == 0 {
		if len(existing) == 0 {
			return nil, false
		}
		cp := make([]T, len(existing))
		copy(cp, existing)
		return cp, true
	}
	cp := make([]T, len(incoming))
	copy(cp, incoming)
	return cp, false
}

func mergeL2Flags(a, b map[string]bool) map[string]bool {
	if len(a) == 0 && len(b) == 0 {
		return nil
	}
	out := make(map[string]bool, len(a)+len(b))
	for k, v := range a {
		if v {
			out[k] = true
		}
	}
	for k, v := range b {
		if v {
			out[k] = true
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func l2CompletedCandidateSet(snapshot *mapper.L2InventorySnapshot) map[string]bool {
	tables := allL2InventoryTables()
	set := make(map[string]bool, len(tables))
	if snapshot == nil {
		return set
	}
	if len(snapshot.CompletedTables) > 0 {
		for _, t := range snapshot.CompletedTables {
			set[t] = true
		}
		return set
	}
	if snapshot.Complete {
		for _, t := range tables {
			set[t] = true
		}
	}
	return set
}

func mergeL2CompletedTables(
	existing, incoming *mapper.L2InventorySnapshot,
	incomingSupplied, preserved, truncated, failedTables map[string]bool,
) []string {
	existingSet := l2CompletedCandidateSet(existing)
	incomingSet := l2CompletedCandidateSet(incoming)

	tables := allL2InventoryTables()
	out := make([]string, 0, len(tables))
	for _, table := range tables {
		if truncated[table] || failedTables[table] || preserved[table] {
			continue
		}
		if incomingSupplied[table] {
			if incomingSet[table] {
				out = append(out, table)
			}
			continue
		}
		if existingSet[table] || incomingSet[table] {
			out = append(out, table)
		}
	}
	return out
}

// PeekL2Snapshots returns copies of pending L2 snapshots without removing them.
func (p *MapperResultPublisher) PeekL2Snapshots() []*mapper.L2InventorySnapshot {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.l2Snapshots) == 0 {
		return nil
	}

	keys := make([]string, 0, len(p.l2Snapshots))
	for k := range p.l2Snapshots {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	out := make([]*mapper.L2InventorySnapshot, 0, len(keys))
	for _, k := range keys {
		if snap := p.l2Snapshots[k]; snap != nil {
			cp := *snap
			out = append(out, &cp)
		}
	}
	return out
}

// AckL2Snapshots removes delivered L2 snapshots matching (DeviceUID, Generation).
func (p *MapperResultPublisher) AckL2Snapshots(acked []SnapshotAck) {
	if len(acked) == 0 {
		return
	}

	p.mu.Lock()
	defer p.mu.Unlock()

	for _, ack := range acked {
		cur := p.l2Snapshots[ack.DeviceUID]
		if cur != nil && cur.Generation == ack.Generation {
			delete(p.l2Snapshots, ack.DeviceUID)
		}
	}
}

// PublishRoutingSnapshot implements mapper.RoutingSnapshotPublisher, retaining
// the latest control-plane routing snapshot per device until acknowledged.
func (p *MapperResultPublisher) PublishRoutingSnapshot(_ context.Context, snapshot *mapper.RoutingSnapshot) error {
	if snapshot == nil || strings.TrimSpace(snapshot.DeviceUID) == "" {
		return nil
	}

	snapCopy := *snapshot
	p.mu.Lock()
	if p.routingSnapshots == nil {
		p.routingSnapshots = make(map[string]*mapper.RoutingSnapshot)
	}
	p.routingSnapshots[snapCopy.DeviceUID] = &snapCopy
	p.seq++
	p.mu.Unlock()

	return nil
}

// PeekRoutingSnapshots returns copies of pending routing snapshots without removing them.
func (p *MapperResultPublisher) PeekRoutingSnapshots() []*mapper.RoutingSnapshot {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.routingSnapshots) == 0 {
		return nil
	}

	keys := make([]string, 0, len(p.routingSnapshots))
	for k := range p.routingSnapshots {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	out := make([]*mapper.RoutingSnapshot, 0, len(keys))
	for _, k := range keys {
		if snap := p.routingSnapshots[k]; snap != nil {
			cp := *snap
			out = append(out, &cp)
		}
	}
	return out
}

// AckRoutingSnapshots removes delivered routing snapshots matching (DeviceUID, ObservedAt).
func (p *MapperResultPublisher) AckRoutingSnapshots(acked []SnapshotAck) {
	if len(acked) == 0 {
		return
	}

	p.mu.Lock()
	defer p.mu.Unlock()

	for _, ack := range acked {
		cur := p.routingSnapshots[ack.DeviceUID]
		if cur != nil && cur.ObservedAt.UnixNano() == ack.Generation {
			delete(p.routingSnapshots, ack.DeviceUID)
		}
	}
}

func buildNeighborIdentityPayload(identity *mapper.TopologyNeighborIdentity) map[string]interface{} {
	if identity == nil {
		return nil
	}

	payload := map[string]interface{}{}
	if identity.ManagementIP != "" {
		payload["management_ip"] = identity.ManagementIP
	}
	if identity.DeviceID != "" {
		payload["device_id"] = identity.DeviceID
	}
	if identity.ChassisID != "" {
		payload["chassis_id"] = identity.ChassisID
	}
	if identity.PortID != "" {
		payload["port_id"] = identity.PortID
	}
	if identity.PortDescr != "" {
		payload["port_descr"] = identity.PortDescr
	}
	if identity.SystemName != "" {
		payload["system_name"] = identity.SystemName
	}

	return payload
}

func (p *MapperResultPublisher) Drain(max int) ([]map[string]interface{}, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.results) == 0 {
		return nil, false
	}

	if max <= 0 || max > len(p.results) {
		max = len(p.results)
	}

	batch := make([]map[string]interface{}, max)
	copy(batch, p.results[:max])
	p.results = p.results[max:]

	return batch, true
}

func (p *MapperResultPublisher) DrainInterfaces(max int) ([]map[string]interface{}, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.ifaces) == 0 {
		return nil, false
	}

	if max <= 0 || max > len(p.ifaces) {
		max = len(p.ifaces)
	}

	batch := make([]map[string]interface{}, max)
	copy(batch, p.ifaces[:max])
	p.ifaces = p.ifaces[max:]

	return batch, true
}

func (p *MapperResultPublisher) DrainTopology(max int) ([]map[string]interface{}, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.links) == 0 {
		return nil, false
	}

	if max <= 0 || max > len(p.links) {
		max = len(p.links)
	}

	batch := make([]map[string]interface{}, max)
	copy(batch, p.links[:max])
	p.links = p.links[max:]

	return batch, true
}

func (p *MapperResultPublisher) PublishHardwareTelemetry(_ context.Context, envelopes []mapper.HardwareMetricEnvelope) error {
	if len(envelopes) == 0 {
		return nil
	}

	now := time.Now().UTC()
	queued := make([]mapper.HardwareMetricEnvelope, len(envelopes))
	copy(queued, envelopes)
	for i := range queued {
		if queued[i].ObservedAt.IsZero() {
			queued[i].ObservedAt = now
		}
	}

	p.mu.Lock()
	p.hardwareTelemetry = append(p.hardwareTelemetry, queued...)
	p.seq += uint64(len(queued))
	p.mu.Unlock()

	return nil
}

func (p *MapperResultPublisher) DrainHardwareTelemetry(max int) ([]mapper.HardwareMetricEnvelope, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if len(p.hardwareTelemetry) == 0 {
		return nil, false
	}

	if max <= 0 || max > len(p.hardwareTelemetry) {
		max = len(p.hardwareTelemetry)
	}

	batch := make([]mapper.HardwareMetricEnvelope, max)
	copy(batch, p.hardwareTelemetry[:max])
	p.hardwareTelemetry = p.hardwareTelemetry[max:]

	return batch, true
}

func buildMapperDeviceMetadata(device *mapper.DiscoveredDevice) map[string]string {
	metadata := map[string]string{
		"source":    "mapper",
		"device_id": device.DeviceID,
	}

	// Distinguish device-level mapper MAC from per-interface MAC observations.
	// Downstream identity logic only uses mapper MACs that are explicitly marked primary.
	if device.MAC != "" {
		metadata["identity_mac_kind"] = "primary"
	}

	if device.SysDescr != "" {
		metadata["sys_descr"] = device.SysDescr
		metadata["snmp_description"] = device.SysDescr
	}
	if device.SysObjectID != "" {
		metadata["sys_object_id"] = device.SysObjectID
	}
	if device.SysName != "" {
		metadata["sys_name"] = device.SysName
		metadata["snmp_name"] = device.SysName
	}
	if device.SysContact != "" {
		metadata["sys_contact"] = device.SysContact
		// "sysOwner" is not a standard SNMPv2-MIB scalar; treat sysContact as owner hint.
		metadata["sys_owner"] = device.SysContact
		metadata["snmp_owner"] = device.SysContact
	}
	if device.SysLocation != "" {
		metadata["sys_location"] = device.SysLocation
		metadata["snmp_location"] = device.SysLocation
	}
	if device.IPForwarding != 0 {
		metadata["ip_forwarding"] = fmt.Sprintf("%d", device.IPForwarding)
	}
	if device.BridgeBaseMAC != "" {
		metadata["bridge_base_mac"] = device.BridgeBaseMAC
	}
	if device.Uptime != 0 {
		metadata["uptime"] = fmt.Sprintf("%d", device.Uptime)
	}

	for key, value := range device.Metadata {
		metadata[key] = value
	}

	return metadata
}

func buildMapperSNMPFingerprint(fp *mapper.SNMPFingerprint) map[string]interface{} {
	if fp == nil {
		return nil
	}

	out := map[string]interface{}{}

	if fp.System != nil {
		out["system"] = map[string]interface{}{
			"sys_name":      fp.System.SysName,
			"sys_descr":     fp.System.SysDescr,
			"sys_object_id": fp.System.SysObjectID,
			"sys_contact":   fp.System.SysContact,
			"sys_location":  fp.System.SysLocation,
			"ip_forwarding": fp.System.IPForwarding,
		}
	}

	if fp.Bridge != nil {
		out["bridge"] = map[string]interface{}{
			"bridge_base_mac":           fp.Bridge.BridgeBaseMAC,
			"bridge_port_count":         fp.Bridge.BridgePortCount,
			"stp_forwarding_port_count": fp.Bridge.STPForwardingPortCount,
		}
	}

	if fp.VLAN != nil {
		vlan := map[string]interface{}{
			"vlan_ids_seen": fp.VLAN.VLANIDsSeen,
		}

		pvidDistribution := make([]map[string]interface{}, 0, len(fp.VLAN.PVIDDistribution))
		for _, c := range fp.VLAN.PVIDDistribution {
			pvidDistribution = append(pvidDistribution, map[string]interface{}{
				"pvid":  c.PVID,
				"count": c.Count,
			})
		}
		vlan["pvid_distribution"] = pvidDistribution

		portEvidence := make([]map[string]interface{}, 0, len(fp.VLAN.PortEvidence))
		for _, ev := range fp.VLAN.PortEvidence {
			portEvidence = append(portEvidence, map[string]interface{}{
				"vlan_id":            ev.VLANID,
				"egress_ports_hex":   ev.EgressPortsHex,
				"untagged_ports_hex": ev.UntaggedPortsHex,
			})
		}
		vlan["port_evidence"] = portEvidence

		out["vlan"] = vlan
	}

	if fp.InterfaceSummary != nil {
		summary := map[string]interface{}{
			"interface_count":          fp.InterfaceSummary.InterfaceCount,
			"bridge_like_name_count":   fp.InterfaceSummary.BridgeLikeNameCount,
			"wireless_like_name_count": fp.InterfaceSummary.WirelessLikeNameCount,
		}

		typeCounts := make([]map[string]interface{}, 0, len(fp.InterfaceSummary.IfTypeCounts))
		for _, c := range fp.InterfaceSummary.IfTypeCounts {
			typeCounts = append(typeCounts, map[string]interface{}{
				"if_type": c.IfType,
				"count":   c.Count,
			})
		}
		summary["if_type_counts"] = typeCounts

		out["interface_summary"] = summary
	}

	if len(fp.ExtractionErrors) > 0 {
		errors := make(map[string]interface{}, len(fp.ExtractionErrors))
		for k, v := range fp.ExtractionErrors {
			errors[k] = v
		}
		out["extraction_errors"] = errors
	}

	if len(out) == 0 {
		return nil
	}

	return out
}

func buildMapperResultsPayload(updates []map[string]interface{}, agentID, partition string) ([]byte, error) {
	if len(updates) == 0 {
		return nil, nil
	}

	for _, update := range updates {
		if update == nil {
			continue
		}
		if update["agent_id"] == nil {
			update["agent_id"] = agentID
		}
		if update["gateway_id"] == nil {
			update["gateway_id"] = agentID
		}
		if partition == "" {
			partition = defaultPartition
		}
		if update["partition"] == nil {
			update["partition"] = partition
		}
		meta, _ := update["metadata"].(map[string]string)
		if meta == nil {
			meta = map[string]string{}
		}
		if _, ok := meta["sync_service_id"]; !ok && agentID != "" {
			meta["sync_service_id"] = agentID
		}
		update["metadata"] = meta
	}

	return json.Marshal(updates)
}

func buildMapperInterfacePayload(updates []map[string]interface{}, agentID, partition string) ([]byte, error) {
	if len(updates) == 0 {
		return nil, nil
	}

	if partition == "" {
		partition = defaultPartition
	}

	for _, update := range updates {
		if update == nil {
			continue
		}

		if update["agent_id"] == nil {
			update["agent_id"] = agentID
		}
		if update["gateway_id"] == nil {
			update["gateway_id"] = agentID
		}
		if update["partition"] == nil {
			update["partition"] = partition
		}
	}

	return json.Marshal(updates)
}

func buildMapperTopologyPayload(updates []map[string]interface{}, agentID, partition string) ([]byte, error) {
	if len(updates) == 0 {
		return nil, nil
	}

	if partition == "" {
		partition = defaultPartition
	}

	filtered := make([]map[string]interface{}, 0, len(updates))

	for _, update := range updates {
		if update == nil {
			continue
		}
		if mapperTopologyLinkIsCandidateOnly(updateStringMap(update["metadata"])) {
			continue
		}
		if update["agent_id"] == nil {
			update["agent_id"] = agentID
		}
		if update["gateway_id"] == nil {
			update["gateway_id"] = agentID
		}
		if update["partition"] == nil {
			update["partition"] = partition
		}

		filtered = append(filtered, update)
	}

	if len(filtered) == 0 {
		return nil, nil
	}

	return json.Marshal(filtered)
}

func mapperTopologyLinkIsCandidateOnly(metadata map[string]string) bool {
	if len(metadata) == 0 {
		return false
	}

	return strings.EqualFold(strings.TrimSpace(metadata["candidate_only"]), "true")
}

func updateStringMap(value interface{}) map[string]string {
	switch typed := value.(type) {
	case nil:
		return nil
	case map[string]string:
		return typed
	case map[string]interface{}:
		converted := make(map[string]string, len(typed))
		for key, raw := range typed {
			text, ok := raw.(string)
			if !ok {
				continue
			}
			converted[key] = text
		}
		return converted
	default:
		return nil
	}
}
