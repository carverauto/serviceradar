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

// TestVerticalSlice is //integration_tests/edge_record:vertical_slice_test
// (unify-sweep-results-proto task 0.12, "FIRST GREEN VERTICAL SLICE"). It
// drives ONE committed bulk SweepObservationBatchV1 fixture through the REAL
// composed path:
//
//	record -> agent spool -> mTLS gRPC -> gateway -> JetStream PubAck
//	       -> Rust telemetry writer -> STATE_V1 -> Core edge ledger -> idempotent CNPG transaction -> query
//
// using a real embedded JetStream-enabled NATS broker (natsjwt.go), a real
// synthetic mTLS PKI (certs.go), the REAL serviceradar_agent_gateway and
// serviceradar_core_elx Mix release binaries started as literal `bin/<name>
// start` OS subprocesses (releases.go) -- mirroring how docker-compose.yml
// actually deploys them as separate services, so this target starts
// production supervision and configuration, not a hand-assembled substitute
// -- and the real go/cmd/agent binary (agentproc.go) in its normal push-mode
// entry point. Task 0.12's acceptance matrix (groups A-F) is CONJUNCTIVE;
// each is one t.Run subtest below, run in sequence (not parallel) because
// later groups depend on state earlier ones create. Group G is outside that
// matrix: it is task 3.2's composed observation of a record whose origin
// principal differs from the authenticated agent's, and it uses no state an
// earlier group creates.
//
// What is proven exactly, and what is a documented approximation, is called
// out in the comments on each group's handler. Groups E and F make
// claims about a request that is still outstanding, so they read the lane
// accountant's credit ledger (PublisherPool.ledger/1) from inside the gateway
// node over release `rpc` (ledgerwatch.go) while the gateway's NATS proxy
// holds that request in flight (natsproxy.go). Where a fully precise
// black-box proof was not achievable, the closest real approximation is used
// and clearly labeled, per this repo's Hard Rule that "a verification must be
// able to FAIL" -- an approximation that cannot fail is called out as such,
// not disguised as a stronger proof.
package verticalslice

import (
	"bytes"
	"context"
	"crypto/tls"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"

	"github.com/bazelbuild/rules_go/go/runfiles"

	"github.com/carverauto/serviceradar/go/pkg/edge/edgerecord"
	"github.com/carverauto/serviceradar/go/pkg/edge/spool"
	edgev1 "github.com/carverauto/serviceradar/proto/edge/v1"
)

// Bazel injects these at link time via x_defs (see BUILD.bazel) as
// rlocation-relative paths; mustRlocation resolves them to real filesystem
// paths at test runtime through the runfiles manifest.
var (
	gatewayReleaseTarRlocation     string
	coreReleaseTarRlocation        string
	agentBinaryRlocation           string
	telemetryWriterBinaryRlocation string
	// provisionShardRlocation and describeShardRlocation are
	// //rust/integration-db:provision_generation_edge_record's and
	// :describe_shard's binaries, this test's only source of a CNPG
	// identity. This harness EXECS the binaries itself
	// rather than reading a JSON file written by an earlier buildbuddy.yaml
	// shell step and passed via --test_env, because a --test_env value
	// naming a host filesystem path is invisible to a remotely-executed test
	// sandbox (RBE) -- this repo's OWN pattern for crossing that exact
	// boundary (the "generation" database identity) never passes a loose
	// path through an env var either; it always resolves the typed
	// SERVICERADAR_ENV=ci identity from INSIDE the consuming process via
	// declared Bazel data. Running both as data-dependency subprocesses (same
	// technique as nats-server/the agent binary/the two Elixir releases)
	// keeps CNPG resolution on that same, sandbox-safe footing: their own
	// `data` dependencies (//build:run_id_file, the ci instance, the schema
	// generation manifest and policy) travel with them into this test's
	// runfiles.
	provisionShardRlocation string
	describeShardRlocation  string
)

const (
	edgeRecordStreamName          = "TELEMETRY_EDGE_RECORD_V1_BULK"
	stateStreamName               = "STATE_V1"
	stateEdgeLedgerSubjectPrefix  = "state.v1.edge_record_ledger."
	stateEdgeLedgerDurableName    = "state-v1-edge_record_ledger"
	rpcTimeout                    = 30 * time.Second
	pollTimeout                   = 20 * time.Second
	pollInterval                  = 50 * time.Millisecond
	agentPollInterval             = 200 * time.Millisecond
	telemetryWriterStartupTimeout = 120 * time.Second
)

func resolveRlocation(rlocationPath string) (string, error) {
	if rlocationPath == "" {
		return "", fmt.Errorf("rlocation path not set -- BUILD.bazel x_defs missing for this variable")
	}
	return runfiles.Rlocation(rlocationPath)
}

func mustRlocation(t *testing.T, rlocationPath string) string {
	t.Helper()
	resolved, err := resolveRlocation(rlocationPath)
	if err != nil {
		t.Fatalf("resolve rlocation %s: %v", rlocationPath, err)
	}
	return resolved
}

// harness bundles every live component of the composed path for one test
// run. All fields are safe to use directly from subtests; nothing here is
// torn down until the top-level test's Cleanup callbacks fire.
type harness struct {
	t *testing.T

	dir     string
	certSet *CertSet

	nats *NATSHarness
	// gwNATS is the relay the GATEWAY reaches NATS through. Groups E and F
	// withhold the broker's replies there to hold a publish request in
	// flight; core and the test's own clients connect to the broker directly.
	gwNATS *NATSProxy

	gatewayEnv GatewayEnvConfig
	coreEnv    CoreEnvConfig

	gwProc   *ReleaseProcess
	coreProc *ReleaseProcess
	twProc   *TelemetryWriterProcess
	agent    *AgentProcess

	gatewayAddr       string
	gatewayServerName string

	// spoolID is Group A's frozen generation identity. Raw conflict and
	// fencing probes reuse it to address that exact delivery lane.
	spoolID []byte

	groupAFixture *FixtureRecord
	groupAReceipt spool.Receipt
	// groupAStoredBytes is the body JetStream stored for Group A's record,
	// read while the probe held that delivery committed but unacknowledged
	// (the WorkQueue source stream removes it once acknowledged).
	groupAStoredBytes []byte
	// Set only after the outage proves this exact generation/slot remains readable.
	withheldFixture *FixtureRecord
	withheldReceipt spool.Receipt
}

// preservedLogName is the flattened, h.dir-relative name a process log file
// is preserved under (each release/agent process writes its own workDir
// subdirectory): <dir>/core/serviceradar_core_elx.stderr.log becomes
// core__serviceradar_core_elx.stderr.log.
func (h *harness) preservedLogName(path string) string {
	rel, err := filepath.Rel(h.dir, path)
	if err != nil {
		rel = filepath.Base(path)
	}
	return strings.ReplaceAll(rel, string(filepath.Separator), "__")
}

// preserveProcessLogs copies every *.stdout.log/*.stderr.log file under h.dir
// into outDir under its preservedLogName, with both release configurations'
// Secrets() scrubbed, so a CI failure ("event_ledger row never appeared") has
// something to read beyond the bare error string -- see newHarness's
// registration comment for why this must run after every process's own
// Stop() cleanup.
func (h *harness) preserveProcessLogs(outDir string) {
	h.t.Helper()
	secrets := append(h.gatewayEnv.Secrets(), h.coreEnv.Secrets()...)

	_ = filepath.Walk(h.dir, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return nil //nolint:nilerr // best-effort log salvage; a walk error must not fail the test
		}
		if !strings.HasSuffix(path, ".stdout.log") && !strings.HasSuffix(path, ".stderr.log") {
			return nil
		}

		data, readErr := os.ReadFile(path)
		if readErr != nil {
			return nil //nolint:nilerr // best-effort; a partially-written log is still worth what we got
		}
		dest := filepath.Join(outDir, h.preservedLogName(path))
		if writeErr := os.WriteFile(dest, []byte(redactSecrets(string(data), secrets)), 0o600); writeErr != nil {
			h.t.Logf("preserveProcessLogs: write %s: %v", dest, writeErr)
		}
		return nil
	})
}

func TestVerticalSlice(t *testing.T) {
	h := newHarness(t)

	// Group A also produces state (the accepted fixture) every later group
	// depends on, so it MUST run first and its failure should stop the rest.
	fxA := t.Run("GroupA_ProductionCompositionAndTrust", h.testGroupA)
	if !fxA {
		t.Fatal("Group A did not pass; stopping (later groups depend on its accepted fixture)")
	}

	t.Run("GroupB_ExactBytes", h.testGroupB)
	t.Run("GroupC_IdempotentTransaction", h.testGroupC)
	t.Run("GroupD_FailureAndWatermarkOrder", h.testGroupD)
	t.Run("GroupE_RestartOverlap", h.testGroupE)
	t.Run("GroupF_PostHandoffFencing", h.testGroupF)
	t.Run("GroupG_RecordIdentityMismatch", h.testGroupG)
	t.Run("GroupH_LiveAuthorityRevocation", h.testLiveAuthorityRevocation)
}

// ---------------------------------------------------------------------------
// Group G: record identity mismatch.
//
// Task 0.12 item A leaves this observation to task 3.2. Group A's
// mismatched-identity control is a non-agent certificate refused at
// lane_open. This group presents the harness agent's OWN certificate, which
// passes that gate, with a record attributed to a different origin principal,
// and observes the gateway refuse the record as an identity conflict before
// NATS publication.
//
// The record is BuildSweepFixture's, validly signed by the fixture issuer and
// naming the fixtures' network scope, contract and fenced producer, so the
// only thing about it the gateway cannot authorize is
// producer_context.origin_principal_id, which its grant signs as
// otherAgentPrincipalID. It is sent on its own fresh spool id:
//
//  1. The frame is answered by an EdgeDeliveryAckV1, which the gateway sends
//     only on an opened lane, resolving it REJECTED_PERMANENT bound to its
//     event id.
//  2. A correctly attributed publication, sent afterwards on another fresh
//     spool id, lands in CNPG, so the JetStream route and writer were
//     live after the refusal.
//  3. The refused record then has no event_ledger row and no message in the
//     edge-record stream.
// ---------------------------------------------------------------------------

// otherAgentPrincipalID is a synthetic agent principal no harness
// certificate carries.
const otherAgentPrincipalID = "vslice-agent-other"

func (h *harness) testGroupG(t *testing.T) {
	h.requireJetStream(t)

	tlsCfg, err := h.certSet.AgentTLSConfig(h.gatewayServerName)
	if err != nil {
		t.Fatalf("agent tls config: %v", err)
	}
	fx, err := BuildSweepFixture([]byte(otherAgentPrincipalID))
	if err != nil {
		t.Fatalf("build fixture: %v", err)
	}
	spoolID, err := edgerecord.NewUUIDv7()
	if err != nil {
		t.Fatalf("spool id: %v", err)
	}
	if n := h.rpcQueryCount(t, eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID)); n != 0 {
		t.Fatalf("event_ledger row already present before send (count=%d) -- fixture ids not fresh", n)
	}

	// (1) Refused on an opened lane. A lane_open refused Unavailable while the
	// lane's capability is not ready offered nothing, so it is sent again.
	r := h.sendPublication(t, tlsCfg, spoolID, fx, 20*time.Second)
	for deadline := time.Now().Add(pollTimeout); status.Code(r.err) == codes.Unavailable && time.Now().Before(deadline); {
		time.Sleep(pollInterval)
		r = h.sendPublication(t, tlsCfg, spoolID, fx, 20*time.Second)
	}
	if r.err != nil {
		t.Fatalf("the record attributed to another principal was not answered on the agent's session: %v", r.err)
	}
	d := requireSingleDisposition(t, r.msg, spoolID, 1,
		edgev1.EdgeRecordDispositionKind_EDGE_RECORD_DISPOSITION_KIND_REJECTED_PERMANENT)
	if !bytes.Equal(d.GetEventId(), fx.EventID) {
		t.Errorf("REJECTED_PERMANENT disposition event_id = %x, want the fixture's %x", d.GetEventId(), fx.EventID)
	}

	// (2) The pipeline was live after the refusal.
	control, controlSpoolID := h.freshPublication(t)
	if err := h.sendUntilAccepted(t, tlsCfg, controlSpoolID, control); err != nil {
		t.Fatalf("a correctly attributed control publication was not accepted after the refusal: %v", err)
	}
	if n := h.awaitSingleLedgerRow(t, control); n != 1 {
		t.Fatalf("the control publication has %d event_ledger rows after %s, want exactly 1; without it the refused record's absence proves nothing", n, pollTimeout)
	}

	// (3) Nothing of the refused record reached NATS or CNPG.
	if n := h.rpcQueryCount(t, eventLedgerExistsSQL(fx.NetworkScopeID, fx.EventID)); n != 0 {
		t.Errorf("the refused record has %d event_ledger rows, want 0", n)
	}
	if seqs := h.storedMessagesCarrying(t, fx.RecordBytes); len(seqs) != 0 {
		t.Errorf("stream %s stores the refused record at sequences %v, want none", edgeRecordStreamName, seqs)
	}
	if seqs := h.storedStateEdgeMessagesCarrying(t, fx.RecordBytes); len(seqs) != 0 {
		t.Errorf("stream %s stores the refused record at sequences %v, want none", stateStreamName, seqs)
	}
}

// sendOneRawFrame opens a fresh gRPC stream, sends one lane_open + one
// delivery_frame carrying (recordBytes, recordSHA256) at the given spoolID/
// sequence, and returns the first server message received after the
// delivery_frame (which may be a disposition ack, or nil if the stream
// times out waiting -- callers decide what that means for their probe).
// Cancelling ctx drops the stream.
func (h *harness) sendOneRawFrame(
	ctx context.Context, t *testing.T, tlsCfg *tls.Config, spoolID []byte, sequence uint64,
	recordBytes, recordSHA256 []byte, timeout time.Duration,
) (*edgev1.EdgeRecordServerMessage, error) {
	t.Helper()

	conn, err := grpc.NewClient(h.gatewayAddr, grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg)))
	if err != nil {
		return nil, fmt.Errorf("dial: %w", err)
	}
	defer conn.Close()

	client := edgev1.NewEdgeRecordIngestServiceClient(conn)
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	stream, err := client.Stream(ctx)
	if err != nil {
		return nil, fmt.Errorf("open stream: %w", err)
	}

	nonce := make([]byte, 32)
	open := &edgev1.EdgeRecordLaneOpen{
		RouteProfile:            edgev1.EdgeRecordRouteProfile_EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
		TrafficClass:            edgev1.EdgeRecordTrafficClass_EDGE_RECORD_TRAFFIC_CLASS_BULK,
		SpoolId:                 spoolID,
		SequenceBase:            1,
		FirstUnresolvedSequence: sequence,
		SessionNonce:            nonce,
		RequestedByteCredits:    1 << 20,
		RequestedFrameCredits:   8,
	}
	if err := stream.Send(&edgev1.EdgeRecordClientMessage{Payload: &edgev1.EdgeRecordClientMessage_LaneOpen{LaneOpen: open}}); err != nil {
		return nil, fmt.Errorf("send lane_open: %w", err)
	}
	if _, err := stream.Recv(); err != nil {
		return nil, fmt.Errorf("recv lane_open_ack: %w", err)
	}

	frame := &edgev1.EdgeDeliveryFrameV1{
		SpoolId:      spoolID,
		Sequence:     sequence,
		RecordSha256: recordSHA256,
		RecordBytes:  recordBytes,
	}
	if err := stream.Send(&edgev1.EdgeRecordClientMessage{Payload: &edgev1.EdgeRecordClientMessage_DeliveryFrame{DeliveryFrame: frame}}); err != nil {
		return nil, fmt.Errorf("send delivery_frame: %w", err)
	}
	_ = stream.CloseSend()

	msg, err := stream.Recv()
	if err != nil {
		// A timeout/EOF here is a meaningful, real outcome for several
		// probes (e.g. a conflicting or fenced frame may never receive an
		// ack) -- callers interpret this via CNPG state, not this error
		// alone.
		return nil, err
	}
	return msg, nil
}
