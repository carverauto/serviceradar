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

package verticalslice

import (
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// newHarness brings up the complete real composed path once per top-level
// test. It is intentionally NOT reused across TestVerticalSlice invocations
// (there is exactly one) -- every acceptance group shares this single instance.
func newHarness(t *testing.T) *harness {
	t.Helper()

	if testing.Short() {
		t.Skip("vertical slice harness needs real NATS/CNPG/Elixir releases/agent binary; skipped in -short mode (see go/pkg/cli/nats_bootstrap_acl_integration_test.go for the same repo convention). The primary gate is Bazel's requires_shared_fixture()-style tag, not this skip.")
	}

	dir := t.TempDir()
	h := &harness{t: t, dir: dir}

	// Registered FIRST so it runs LAST (t.Cleanup is LIFO) -- after every
	// process's own Stop() cleanup has flushed its stdout/stderr files.
	// t.TempDir() is deleted when the test ends, so without this, a CI
	// failure ("event_ledger row never appeared") leaves NO way to see
	// what the agent/gateway/core processes actually logged: BuildBuddy
	// only preserves files placed under TEST_UNDECLARED_OUTPUTS_DIR (the
	// standard Bazel test convention), which is empty outside `bazel test`.
	if outDir := os.Getenv("TEST_UNDECLARED_OUTPUTS_DIR"); outDir != "" {
		t.Cleanup(func() { h.preserveProcessLogs(outDir) })
	}

	certSet, err := GenerateCertSet(filepath.Join(dir, "certs"), "127.0.0.1")
	if err != nil {
		t.Fatalf("generate cert set: %v", err)
	}
	h.certSet = certSet
	h.gatewayServerName = certSet.GatewayServerName

	natsH, err := StartEmbeddedNATS(filepath.Join(dir, "nats-store"), filepath.Join(dir, "nats-creds"))
	if err != nil {
		t.Fatalf("start embedded nats: %v", err)
	}
	t.Cleanup(natsH.Shutdown)
	h.nats = natsH

	gwNATS, err := StartNATSProxy(natsH.URL)
	if err != nil {
		t.Fatalf("start gateway nats proxy: %v", err)
	}
	t.Cleanup(gwNATS.Close)
	h.gwNATS = gwNATS

	cnpg, cnpgCAFile := resolveCNPG(t, dir)

	ports := freePorts(t, 5)
	grpcPort, gwArtifactPort, gwMetricsPort, coreMetricsPort, twHealthPort := ports[0], ports[1], ports[2], ports[3], ports[4]

	h.gatewayAddr = fmt.Sprintf("127.0.0.1:%d", grpcPort)

	cloakKey, err := GenerateCloakKey()
	if err != nil {
		t.Fatalf("generate cloak key: %v", err)
	}

	// The gateway release bundles serviceradar_core as a normal mix
	// dependency and auto-starts it alongside serviceradar_agent_gateway in
	// the SAME process, so it independently needs DATABASE_URL/CLOAK_KEY too
	// -- see GatewayEnvConfig's doc comment for exactly why.
	h.gatewayEnv = GatewayEnvConfig{
		GRPCPort:      grpcPort,
		ArtifactPort:  gwArtifactPort,
		MetricsPort:   gwMetricsPort,
		CertDir:       certSet.Dir,
		NATSURL:       gwNATS.URL,
		NATSCredsFile: natsH.CredsPath,
		PartitionID:   certSet.PartitionID,
		GatewayID:     "vslice-gateway",
		Domain:        "vslice",
		CNPGHost:      cnpg.Host,
		CNPGPort:      cnpg.Port,
		CNPGDatabase:  cnpg.Database,
		CNPGUsername:  cnpg.Username,
		CNPGPassword:  cnpg.Password,
		CNPGSSLMode:   cnpg.SSLMode,
		CloakKey:      cloakKey,
	}
	registryJSON, err := FixtureContractRegistryJSON()
	if err != nil {
		t.Fatalf("contract registry: %v", err)
	}

	h.coreEnv = CoreEnvConfig{
		ContractRegistryJSON: registryJSON,
		MetricsPort:          coreMetricsPort,
		CNPGHost:             cnpg.Host,
		CNPGPort:             cnpg.Port,
		CNPGDatabase:         cnpg.Database,
		CNPGUsername:         cnpg.Username,
		CNPGPassword:         cnpg.Password,
		CNPGSSLMode:          cnpg.SSLMode,
		CNPGCAFile:           cnpgCAFile,
		CNPGTLSServerName:    cnpg.TLSServerName,
		NATSURL:              natsH.URL,
		NATSCredsFile:        natsH.CredsPath,
		CloakKey:             cloakKey,
	}

	gatewayTarPath := mustRlocation(t, gatewayReleaseTarRlocation)
	coreTarPath := mustRlocation(t, coreReleaseTarRlocation)
	agentBinaryPath := mustRlocation(t, agentBinaryRlocation)
	twBinaryPath := mustRlocation(t, telemetryWriterBinaryRlocation)

	// Extract both release tarballs concurrently so gateway unpacking overlaps
	// with core unpacking and startup instead of sitting sequentially on the critical path.
	type extractResult struct {
		dir string
		err error
	}
	gwExtractCh := make(chan extractResult, 1)
	go func() {
		d, err := ExtractRelease(gatewayTarPath, "serviceradar_agent_gateway", filepath.Join(dir, "gateway"))
		gwExtractCh <- extractResult{dir: d, err: err}
	}()

	coreProc, err := StartRelease(
		t.Context(),
		coreTarPath, "serviceradar_core_elx", filepath.Join(dir, "core"),
		h.coreEnv, fmt.Sprintf("http://127.0.0.1:%d/health", coreMetricsPort), 90*time.Second,
	)
	if err != nil {
		t.Fatalf("start core release: %v", err)
	}
	t.Cleanup(coreProc.Stop)
	h.coreProc = coreProc
	seedIssuerKey(t, coreProc)
	// Core derives its contract registry from the release catalog and signs each epoch; the
	// gateway receives the active epoch with its trust refresh and verifies it there.
	recordRegistryEpoch(t, coreProc)

	gwExtract := <-gwExtractCh
	if gwExtract.err != nil {
		t.Fatalf("extract gateway release: %v", gwExtract.err)
	}
	gwProc, err := StartExtractedRelease(
		t.Context(),
		gwExtract.dir, "serviceradar_agent_gateway", filepath.Join(dir, "gateway"),
		h.gatewayEnv, fmt.Sprintf("http://127.0.0.1:%d/health", gwMetricsPort), 90*time.Second,
	)
	if err != nil {
		t.Fatalf("start gateway release: %v", err)
	}
	t.Cleanup(gwProc.Stop)
	h.gwProc = gwProc

	h.connectTrustCore(t)
	h.installIngestProbe(t)
	h.ensureCutoverMarker(t)

	twProc, err := StartTelemetryWriter(
		t.Context(),
		twBinaryPath, filepath.Join(dir, "telemetry-writer"),
		TelemetryWriterConfig{
			NATSURL:           natsH.URL,
			NATSCredsFile:     natsH.CredsPath,
			CNPGHost:          cnpg.Host,
			CNPGPort:          cnpg.Port,
			CNPGDatabase:      cnpg.Database,
			CNPGUsername:      cnpg.Username,
			CNPGPassword:      cnpg.Password,
			CNPGSSLMode:       cnpg.SSLMode,
			CNPGCAFile:        cnpgCAFile,
			CNPGTLSServerName: cnpg.TLSServerName,
			HealthPort:        twHealthPort,
			ReplicaID:         "vslice-tw-0",
		},
		telemetryWriterStartupTimeout,
	)
	if err != nil {
		t.Fatalf("start telemetry-writer: %v", err)
	}
	t.Cleanup(twProc.Stop)
	h.twProc = twProc

	// Group A registers this UID in Core. Starting the sender here would let
	// its Hello race that registration. The first spool write starts it.
	agentProc, err := PrepareAgent(
		agentBinaryPath, filepath.Join(dir, "agent"), h.gatewayAddr, h.gatewayServerName,
		certSet.AgentComponentID, certSet.CACertPath, certSet.AgentCertPath, certSet.AgentKeyPath,
		agentPollInterval,
	)
	if err != nil {
		t.Fatalf("prepare agent: %v", err)
	}
	t.Cleanup(agentProc.Stop)
	h.agent = agentProc

	return h
}

// seedIssuerKey makes the synthetic fixture issuer key the installation's edge issuer key,
// through the core release (the gateway's embedded serviceradar_core does not start
// ServiceRadar.Repo), right after core boots and before anything asks core to sign or
// publish trust. Core could already have generated and cached a random key in the moment
// between boot and this rpc, so the seed is deterministic rather than insert-only: it
// deletes any stored row, erases core's node cache, inserts the fixture key and then
// requires IssuerKey.configured/0 to return exactly it. A restarted core reads the stored
// fixture key from CNPG.
func seedIssuerKey(t *testing.T, proc *ReleaseProcess) {
	t.Helper()
	expr := fmt.Sprintf(`
alias ServiceRadar.Edge.{EdgeIssuerKeyRecord, IssuerKey}
key = IssuerKey.from_seed(Base.decode64!(%q))
ServiceRadar.Repo.query!("DELETE FROM platform.edge_issuer_key", [])
:persistent_term.erase({ServiceRadar.Edge.IssuerKey, :key})
EdgeIssuerKeyRecord
|> Ash.Changeset.for_create(:generate,
  %%{public_key: Base.encode64(key.public_key), seed: Base.encode64(key.seed)},
  actor: ServiceRadar.Actors.SystemActor.system(:vertical_slice))
|> Ash.create!()
{:ok, ^key} = IssuerKey.configured()
IO.puts("ISSUER_KEY_SEEDED")
`, base64.StdEncoding.EncodeToString(fixtureIssuerSeed()))
	out, err := proc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil || !strings.Contains(out, "ISSUER_KEY_SEEDED") {
		t.Fatalf("seed synthetic edge issuer key: %v\n%s", err, out)
	}
}

// recordRegistryEpoch makes core's release-catalog epoch, signed with the fixture issuer key,
// the installation's active registry epoch, which core's trust document then carries to the
// gateway. Core recorded an epoch at boot, possibly signed with a key it generated before
// seedIssuerKey replaced it; that row would no longer verify, so every row is deleted and the
// epoch recorded again. A core started later finds its catalog active and inserts nothing.
func recordRegistryEpoch(t *testing.T, proc *ReleaseProcess) {
	t.Helper()
	const expr = `
alias ServiceRadar.Edge.ContractRegistry
ServiceRadar.Repo.query!("DELETE FROM platform.edge_contract_registry_epochs", [])
:ok = ContractRegistry.invalidate()
{:ok, %{role: :active}} = ContractRegistry.ensure_local_epoch()
{:ok, %{state: :active}} = ContractRegistry.active_epoch()
IO.puts("REGISTRY_EPOCH_ACTIVE")
`
	out, err := proc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil || !strings.Contains(out, "REGISTRY_EPOCH_ACTIVE") {
		t.Fatalf("record core's registry epoch: %v\n%s", err, out)
	}
}
