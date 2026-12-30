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

package main

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent"
	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	edgesender "github.com/carverauto/serviceradar/go/pkg/edge/sender"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	srgrpc "github.com/carverauto/serviceradar/go/pkg/grpc"
	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/models"
	"github.com/carverauto/serviceradar/proto"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// Each poll drains a lane across consecutive bounded generation sessions until empty, failed, or stalled.
const (
	defaultEdgeRecordSenderPollInterval  = 30 * time.Second
	edgeRecordSenderRequestedByteCredits = 8 << 20 // 8 MiB
	edgeRecordSenderRequestedFrameCreds  = 256
	edgeRecordSenderSetupInitialBackoff  = time.Second
)

// runEdgeRecordSender drains the agent spool over a dedicated
// EdgeRecordIngestService.Stream mTLS connection: one concurrent worker per
// configured lane, for as long as ctx stays alive. It runs while the spool is
// open; a spool that did not open leaves nothing to send.
//
// The sender persists validated terminal dispositions before advancing its
// local resolved prefix, then reclaims a drained segment whose records are
// accepted or permanently rejected. Permanently rejected records are
// quarantined first, and each rejection code is logged once per run.
//
// A missing gateway address is a configuration error and stops the sender. Any
// other setup failure (security provider before its certificate files
// exist, client or sender construction) is retried with a doubling delay capped
// at the poll interval until setup succeeds or ctx ends.
func runEdgeRecordSender(ctx context.Context, cfg *agent.ServerConfig, sp *agent.RecordSpool, log logger.Logger) {
	if sp == nil {
		return
	}
	logLegacyEdgeStorage(sp, log)
	var startup agent.RecordSpoolCursor
	for source, ok := sp.NextSource(&startup); ok; source, ok = sp.NextSource(&startup) {
		logEdgeSpoolRestart(source.Source.RestartResolution(), source.Identity, log)
	}
	esCfg := cfg.EdgeRecordSender
	if esCfg == nil {
		esCfg = &agent.EdgeRecordSenderConfig{}
	}

	addr := esCfg.GatewayAddr
	if addr == "" {
		addr = cfg.GatewayAddr
	}
	security := esCfg.Security
	if security == nil {
		security = cfg.GatewaySecurity
	}
	if addr == "" {
		log.Error().Msg("Edge record sender has no gateway address")
		return
	}
	spoolDir := cfg.EdgeRecordSpoolDir()

	interval := time.Duration(esCfg.PollInterval)
	if interval <= 0 {
		interval = defaultEdgeRecordSenderPollInterval
	}

	delay := min(edgeRecordSenderSetupInitialBackoff, interval)
	for {
		senders, late, closeSender, err := newEdgeRecordSenders(ctx, addr, security, sp, log)
		if err == nil {
			defer closeSender()
			log.Info().Str("addr", addr).Str("spool_dir", spoolDir).Dur("interval", interval).
				Msg("Edge record sender starting")
			go pollLegacyHandoff(ctx, sp, interval, log)
			go pollEdgeRecordSender(ctx, late, edgeRecordPoll{interval: interval}, log)
			pollEdgeRecordSenders(ctx, senders, interval, log)
			return
		}
		log.Warn().Err(err).Str("addr", addr).Dur("retry_in", delay).Msg("Edge record sender setup failed")
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		delay = min(2*delay, interval)
	}
}

// newEdgeRecordSenders builds finite lane workers over one shared connection. The returned
// close function releases the client and security provider.
func newEdgeRecordSenders(
	ctx context.Context,
	addr string,
	security *models.SecurityConfig,
	sp *agent.RecordSpool,
	log logger.Logger,
) ([]*edgeLaneSender, *edgeLateSender, func(), error) {
	securityProvider, err := srgrpc.NewSecurityProvider(ctx, security, log)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("build edge record sender security provider: %w", err)
	}

	client, err := srgrpc.NewClient(ctx, srgrpc.ClientConfig{
		Address:          addr,
		SecurityProvider: securityProvider,
		Logger:           log,
	})
	if err != nil {
		_ = securityProvider.Close()
		return nil, nil, nil, fmt.Errorf("dial edge record gateway: %w", err)
	}
	closeAll := func() {
		_ = client.Close()
		_ = securityProvider.Close()
	}

	gatewayClient := proto.NewAgentGatewayServiceClient(client.GetConnection())
	sessions := &edgeSourceSessions{}
	coordinator := agent.NewRecoveryCoordinator(sp, proto.NewAgentGatewayServiceClient(client.GetConnection()), sessions.suspend)
	var senders []*edgeLaneSender
	for _, key := range sp.DeliveryLanes() {
		senders = append(senders, &edgeLaneSender{store: sp, lane: key, coordinator: coordinator, sessions: sessions,
			client: edgev1.NewEdgeRecordIngestServiceClient(client.GetConnection()),
			grants: gatewayGrantRenewer{client: proto.NewAgentGatewayServiceClient(client.GetConnection())}})
	}
	late := &edgeLateSender{store: sp, client: edgev1.NewEdgeRecordIngestServiceClient(client.GetConnection()),
		grants: gatewayLateGrantIssuer{client: gatewayClient}}
	return senders, late, closeAll, nil
}

// edgeLaneSender resumes after the generation it last visited and wraps to the
// lane's first generation when it reaches the end, so a lane with one live
// generation is sent every run. A run ends at the first generation with records
// to send, or with ErrNoUnresolvedRecords after one full pass over the lane.
// Independent lane workers keep a stalled bulk stream from holding recovery
// delivery.
type edgeLaneSender struct {
	coordinator *agent.RecoveryCoordinator
	sessions    *edgeSourceSessions
	store       *agent.RecordSpool
	client      edgesender.StreamClient
	grants      gatewayGrantRenewer
	lane        spool.LaneKey
	ordinal     uint64
}

func (s *edgeLaneSender) RunOnce(ctx context.Context) (edgesender.Result, error) {
	if s.coordinator != nil && !s.coordinator.Ready() {
		return edgesender.Result{}, agent.ErrRecoveryPending
	}
	start, wrapped := s.ordinal, s.ordinal == 0
	for {
		if err := ctx.Err(); err != nil {
			return edgesender.Result{}, err
		}
		source, ok := s.store.NextLaneSource(s.lane, &s.ordinal)
		if !ok || (wrapped && start != 0 && source.Identity.Ordinal > start) {
			if wrapped {
				s.ordinal = 0
				return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
			}
			s.ordinal, wrapped = 0, true
			continue
		}
		result, err := s.runSource(ctx, source)
		if errors.Is(err, edgesender.ErrNoUnresolvedRecords) {
			continue
		}
		if err != nil {
			err = fmt.Errorf("generation %x lane %s/%s: %w", source.Identity.SpoolID,
				source.Identity.Lane.RouteProfile, source.Identity.Lane.TrafficClass, err)
		}
		return result, err
	}
}

func (s *edgeLaneSender) runSource(ctx context.Context, source agent.RecordSpoolSource) (edgesender.Result, error) {
	if s.sessions != nil {
		generation, ok := source.Source.(*spool.Generation)
		if !ok {
			return edgesender.Result{}, spool.ErrRecoveryPlan
		}
		sessionCtx, finish, err := s.sessions.begin(ctx, generation)
		if err != nil {
			return edgesender.Result{}, err
		}
		defer finish()
		ctx = sessionCtx
	}

	if generation, ok := source.Source.(*spool.Generation); ok {
		drained := generation.NextSequence() == generation.Resolved()+1
		if drained && !generation.NeedsReclaim() {
			return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
		}
		held, err := generation.RecoverySourceHeld()
		if err != nil {
			return edgesender.Result{}, err
		}
		if held {
			return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
		}
		if drained {
			if err := generation.ReclaimResolved(); err != nil {
				return edgesender.Result{}, err
			}
			return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
		}
	}
	config := edgesender.Config{
		SpoolID: source.Identity.SpoolID, RouteProfile: source.Identity.Lane.RouteProfile,
		TrafficClass:            source.Identity.Lane.TrafficClass,
		RequestedByteCredits:    edgeRecordSenderRequestedByteCredits,
		RequestedFrameCredits:   edgeRecordSenderRequestedFrameCreds,
		PersistAcknowledgements: true, Grants: s.grants,
	}
	if s.coordinator != nil {
		delivery, err := s.coordinator.Delivery(source.Source.(*spool.Generation))
		if err != nil {
			return edgesender.Result{}, err
		}
		if delivery != nil {
			config.BeforeResolve = delivery.BeforeResolve
			if delivery.RequiresCopyGrant() {
				config.Grants = delivery
				config.RequireDeliveryGrant = true
			}
		}
	}
	if s.store.LatePeerVersion() >= edgerecord.LateAdmissionProtocolVersion {
		// This gateway may resolve a stale- or missing-fence record
		// LATE_ADMISSION_REQUIRED; the bytes go to late storage first.
		config.LateAdmissionProtocolVersion = edgerecord.LateAdmissionProtocolVersion
		config.Relocate = s.store.RelocateLate
	}
	sender, err := edgesender.New(source.Source, s.client, config)
	if err != nil {
		return edgesender.Result{}, err
	}
	return sender.RunOnce(ctx)
}

// edgeLateSender delivers late generations and foreign-origin holds, one LATE
// session per generation, only while the gateway advertises late admission. Until
// then they stay on disk, accounted and reported as late_pending_gateway_support.
type edgeLateSender struct {
	store  *agent.RecordSpool
	client edgesender.StreamClient
	grants gatewayLateGrantIssuer
}

func (s *edgeLateSender) RunOnce(ctx context.Context) (edgesender.Result, error) {
	var (
		last   edgesender.Result
		failed edgesender.Result
		errs   []error
	)
	if err := s.store.ReclaimResolvedLate(ctx); err != nil {
		errs = append(errs, err)
	}
	if s.store.LatePeerVersion() < edgerecord.LateAdmissionProtocolVersion {
		if len(errs) > 0 {
			return edgesender.Result{}, errors.Join(errs...)
		}
		return edgesender.Result{}, edgesender.ErrNoUnresolvedRecords
	}
	for _, source := range s.store.LateSources() {
		if err := ctx.Err(); err != nil {
			errs = append(errs, err)
			break
		}
		config := edgesender.Config{
			SpoolID: source.Identity.SpoolID, RouteProfile: source.Identity.Lane.RouteProfile,
			TrafficClass:                 source.Identity.Lane.TrafficClass,
			RequestedByteCredits:         edgeRecordSenderRequestedByteCredits,
			RequestedFrameCredits:        edgeRecordSenderRequestedFrameCreds,
			PersistAcknowledgements:      true,
			LateAdmission:                true,
			LateAdmissionProtocolVersion: edgerecord.LateAdmissionProtocolVersion,
		}
		// A hold is security quarantine only: core issues it no grant, so none is asked for.
		if !source.Hold {
			config.Grants = s.grants
		}
		sender, err := edgesender.New(source.Source, s.client, config)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		result, err := sender.RunOnce(ctx)
		if errors.Is(err, edgesender.ErrNoUnresolvedRecords) {
			continue
		}
		if err != nil {
			errs = append(errs, fmt.Errorf("late generation %x: %w", source.Identity.SpoolID, err))
			failed = result
			continue
		}
		// Preserve a progressing result so an empty or stalled later source
		// does not hide forward progress made earlier in the same pass.
		if madeEdgeRecordProgress(result) || !madeEdgeRecordProgress(last) {
			last = result
		}
	}
	if len(errs) > 0 {
		return failed, errors.Join(errs...)
	}
	if len(last.Sent) == 0 {
		return last, edgesender.ErrNoUnresolvedRecords
	}
	return last, nil
}

// gatewayLateGrantIssuer asks the gateway for core's production-time decision
// (IssueEdgeLateAdmissionGrants) for records of one late generation.
type gatewayLateGrantIssuer struct {
	client proto.AgentGatewayServiceClient
}

func (g gatewayLateGrantIssuer) RenewDeliveryGrants(
	ctx context.Context, spoolID []byte, records []spool.Record,
) (map[uint64]*edgev1.EdgeSignedCapabilityV1, error) {
	req := &proto.EdgeDeliveryGrantRequest{SpoolId: spoolID}
	for _, rec := range records {
		req.Records = append(req.Records, &proto.EdgeDeliveryGrantRecord{Sequence: rec.Sequence, RecordBytes: rec.Body})
	}
	resp, err := g.client.IssueEdgeLateAdmissionGrants(ctx, req, srgrpc.WithoutRetry())
	if err != nil {
		return nil, err
	}
	granted := make(map[uint64]*edgev1.EdgeSignedCapabilityV1, len(resp.GetResults()))
	for _, result := range resp.GetResults() {
		if capability := result.GetDeliveryCapability(); capability != nil {
			granted[result.GetSequence()] = capability
		}
	}
	return granted, nil
}

type edgeRecordRunner interface {
	RunOnce(context.Context) (edgesender.Result, error)
}

// gatewayGrantRenewer asks the gateway the sender delivers to for delivery
// grants (RenewEdgeDeliveryGrants), over the same mTLS connection.
type gatewayGrantRenewer struct {
	client proto.AgentGatewayServiceClient
}

func (g gatewayGrantRenewer) RenewDeliveryGrants(
	ctx context.Context, spoolID []byte, records []spool.Record,
) (map[uint64]*edgev1.EdgeSignedCapabilityV1, error) {
	req := &proto.EdgeDeliveryGrantRequest{SpoolId: spoolID}
	for _, rec := range records {
		req.Records = append(req.Records, &proto.EdgeDeliveryGrantRecord{Sequence: rec.Sequence, RecordBytes: rec.Body})
	}
	resp, err := g.client.RenewEdgeDeliveryGrants(ctx, req, srgrpc.WithoutRetry())
	if err != nil {
		return nil, err
	}
	granted := make(map[uint64]*edgev1.EdgeSignedCapabilityV1, len(resp.GetResults()))
	for _, result := range resp.GetResults() {
		if capability := result.GetDeliveryCapability(); capability != nil {
			granted[result.GetSequence()] = capability
		}
	}
	return granted, nil
}

// runEdgeRecordSenderOnce reports progress only after an error-free pass.
// A lane tries one delivery session, while a late pass can try several sources.
func runEdgeRecordSenderOnce(ctx context.Context, s edgeRecordRunner, log logger.Logger) bool {
	runCtx, cancel := context.WithTimeout(ctx, defaultEdgeRecordSenderPollInterval)
	defer cancel()
	result, err := s.RunOnce(runCtx)
	if result.GrantRenewal != nil {
		log.Warn().Err(result.GrantRenewal).
			Msg("Edge record sender could not obtain delivery grants; records under lapsed authority stay unresolved")
	}
	if err != nil {
		if errors.Is(err, edgesender.ErrNoUnresolvedRecords) {
			return false
		}
		var gap *edgesender.CoverageGapError
		if errors.As(err, &gap) {
			log.Error().Err(err).Uint64("gap_sequence", gap.Slot.Sequence).
				Uint64("resolved_through", gap.ResolvedThrough).
				Msg("Edge spool lane wedged; recovery coverage required; delivery cannot cross this generation gap")
		}
		// A failed run still reports the highest sequence it sent and how far
		// the gateway acknowledged: a run that never received a durability
		// ack must show a remote prefix below the entries it attempted.
		log.Warn().Err(err).
			Int("sent", len(result.Sent)).
			Uint64("highest_sent", highestSentSequence(result)).
			Uint64("remote_resolved_through", result.RemoteResolvedThrough).
			Msg("Edge record sender run failed")
		logPermanentRejections(result.Dispositions, log)
		return false
	}

	log.Info().
		Int("sent", len(result.Sent)).
		Uint64("highest_sent", highestSentSequence(result)).
		Int("dispositions", len(result.Dispositions)).
		Uint64("remote_resolved_through", result.RemoteResolvedThrough).
		Msg("Edge record sender drained spool lane")
	logPermanentRejections(result.Dispositions, log)
	return madeEdgeRecordProgress(result)
}

// logPermanentRejections reports, once per gateway rejection code, the records
// a run saw rejected permanently. The spool quarantines them on reclaim; this
// is the operator's record of why.
func logPermanentRejections(dispositions []*edgev1.EdgeRecordDisposition, log logger.Logger) {
	counts := map[string]int{}
	var codes []string
	for _, d := range dispositions {
		if d.GetKind() != edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT {
			continue
		}
		if counts[d.GetRejectionCode()] == 0 {
			codes = append(codes, d.GetRejectionCode())
		}
		counts[d.GetRejectionCode()]++
	}
	for _, code := range codes {
		log.Warn().
			Str("rejection_code", code).
			Int("records", counts[code]).
			Msg("Edge record gateway rejected records permanently; they move to local spool quarantine")
	}
}

// lowestSentSequence is the first sequence a run sent, or 0 when it sent
// none. The sender appends sequences in spool order.
func lowestSentSequence(result edgesender.Result) uint64 {
	if len(result.Sent) > 0 {
		return result.Sent[0]
	}
	return 0
}

// madeEdgeRecordProgress reports whether a run sent at least one record and
// resolved through at least the first sequence it sent.
func madeEdgeRecordProgress(result edgesender.Result) bool {
	return len(result.Sent) > 0 && result.RemoteResolvedThrough >= lowestSentSequence(result)
}

// highestSentSequence is the last sequence a run sent, or 0 when it sent
// none. The sender appends sequences in spool order.
func highestSentSequence(result edgesender.Result) uint64 {
	if n := len(result.Sent); n > 0 {
		return result.Sent[n-1]
	}
	return 0
}
