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

package cli

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/nats-io/nats.go"

	"github.com/carverauto/serviceradar/go/pkg/nats/accounts"
)

func TestBootstrapCollectorCredentials(t *testing.T) {
	paths := &natsBootstrapPaths{outputDir: t.TempDir()}
	if err := writeCollectorCredentials("platform", bootstrapTestAccount(t), paths); err != nil {
		t.Fatal(err)
	}
	if paths.coreCredsPath != filepath.Join(paths.outputDir, "core.creds") {
		t.Fatalf("wrong core creds path %q", paths.coreCredsPath)
	}
	coreData, err := os.ReadFile(paths.coreCredsPath)
	if err != nil {
		t.Fatal(err)
	}
	assertCoreTrapProvisioning(t, decodeUserClaims(t, string(coreData)))
	for _, tt := range []struct {
		name, path string
		required   []string
	}{
		{"bmp-collector", paths.bmpCollectorCredsPath, []string{"arancini.updates.>", "arancini.peers.>", "arancini.routers.>", "$JS.API.STREAM.INFO.ARANCINI_CAUSAL", "$JS.API.STREAM.CREATE.ARANCINI_CAUSAL", "$JS.API.STREAM.UPDATE.ARANCINI_CAUSAL"}},
		{"flow-collector", paths.flowCollectorCredsPath, []string{"flows.raw.>"}},
		{"log-collector", paths.logCollectorCredsPath, []string{"logs.normalized.syslog", "logs.otel", "$JS.API.STREAM.INFO.events", "$JS.API.STREAM.CREATE.events", "$JS.API.STREAM.UPDATE.events", "$JS.API.STREAM.INFO.KV_serviceradar-zen-rules"}},
		{"trapd", paths.trapdCredsPath, []string{"traps.snmp.v1.default.*", "metrics.trapd.*", "$JS.API.STREAM.INFO.KV_serviceradar-snmp-mibs"}},
		{"gnmi-collector", paths.gnmiCollectorCredsPath, []string{"metrics.v1.*.gnmi.>", "events.ocsf.gnmi.v1", "serviceradar.control.gnmi.credentials.redeem", "$JS.API.STREAM.INFO.KV_serviceradar-gnmi-desired", "$JS.API.STREAM.INFO.KV_gnmi_block_leases", "$KV.gnmi_block_leases.>"}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if tt.path != filepath.Join(paths.outputDir, tt.name+".creds") {
				t.Fatalf("wrong path %q", tt.path)
			}
			data, err := os.ReadFile(tt.path)
			if err != nil {
				t.Fatal(err)
			}
			claims := decodeUserClaims(t, string(data))
			for _, subj := range tt.required {
				if !slices.Contains(claims.Pub.Allow, subj) {
					t.Errorf("missing %s in %v", subj, claims.Pub.Allow)
				}
			}
			for _, subj := range []string{">", "logs.>", "logs.normalized.>", "logs.syslog", "logs.snmp", "$JS.API.>", "$JS.API.STREAM.CREATE.SNMP_TRAPS", "$JS.*.API.STREAM.INFO.SNMP_TRAPS", "$JS.*.API.STREAM.CREATE.SNMP_TRAPS", "traps.snmp.v1.>", "arancini.>", "bmp.events.>"} {
				if slices.Contains(claims.Pub.Allow, subj) {
					t.Errorf("unexpected grant %s", subj)
				}
			}
			if !slices.Contains(claims.Sub.Allow, "_INBOX.>") {
				t.Error("cannot receive acknowledgments")
			}
			if (tt.name == "trapd") != slices.Contains(claims.Pub.Allow, "traps.snmp.v1.default.*") ||
				(tt.name == "log-collector") != slices.Contains(claims.Pub.Allow, "logs.normalized.syslog") ||
				(tt.name == "gnmi-collector") != slices.Contains(claims.Pub.Allow, "metrics.v1.*.gnmi.>") {
				t.Error("collector subjects are not scoped by producer")
			}
			if tt.name == "gnmi-collector" {
				if !slices.Contains(claims.Sub.Allow, "serviceradar.control.gnmi.probe.>") {
					t.Errorf("gnmi-collector missing probe subscription in %v", claims.Sub.Allow)
				}
				if !slices.Contains(claims.Pub.Deny, "$KV.serviceradar-gnmi-desired.>") {
					t.Errorf("gnmi-collector must deny writes to desired-state KV in %v", claims.Pub.Deny)
				}
				if claims.Resp == nil || claims.Resp.MaxMsgs != 16 {
					t.Errorf("gnmi-collector must allow responses (MaxMsgs=16), got %+v", claims.Resp)
				}
			}
		})
	}
}

func TestGenerateGNMICollectorCreds_EdgeDomainAndPoolScoping(t *testing.T) {
	seed := bootstrapTestAccount(t)

	// Pool-scoped hub credentials sign cleanly through go/pkg/nats/accounts.
	hubCreds, err := GenerateGNMICollectorCredsWithSigningKey("platform", "", seed, "pool-hub-01", "")
	if err != nil {
		t.Fatalf("GenerateGNMICollectorCredsWithSigningKey(hub): %v", err)
	}
	hubClaims := decodeUserClaims(t, hubCreds.CredsFileContent)
	if !slices.Contains(hubClaims.Sub.Allow, "serviceradar.control.gnmi.probe.pool-hub-01") {
		t.Errorf("expected pool-scoped probe subject in %v", hubClaims.Sub.Allow)
	}
	if slices.Contains(hubClaims.Sub.Allow, "serviceradar.control.gnmi.probe.>") {
		t.Errorf("pool-scoped cred must not subscribe to wildcard probe subject: %v", hubClaims.Sub.Allow)
	}

	// Edge-domain permission builder scopes JetStream API requests to $JS.<edge_domain>.API.
	edgePerms, userName, err := GNMICollectorPermissions("pool-edge-01", "edge_site01")
	if err != nil {
		t.Fatalf("GNMICollectorPermissions: %v", err)
	}
	if userName != "gnmi-collector-pool-edge-01" {
		t.Errorf("unexpected userName %q", userName)
	}

	for _, wantPub := range []string{
		"metrics.v1.*.gnmi.>",
		"events.ocsf.gnmi.v1",
		"serviceradar.control.gnmi.credentials.redeem",
		"$JS.edge_site01.API.INFO",
		"$JS.edge_site01.API.STREAM.INFO.KV_serviceradar-gnmi-desired",
		"$JS.edge_site01.API.DIRECT.GET.KV_serviceradar-gnmi-desired.>",
		"$JS.edge_site01.API.STREAM.INFO.KV_gnmi_block_leases",
		"$JS.edge_site01.API.STREAM.CREATE.KV_gnmi_block_leases",
		"$KV.gnmi_block_leases.>",
	} {
		if !slices.Contains(edgePerms.PublishAllow, wantPub) {
			t.Errorf("edge gnmi-collector pub allow missing %q in %v", wantPub, edgePerms.PublishAllow)
		}
	}
	for _, forbiddenHub := range []string{
		"$JS.API.INFO",
		"$JS.API.STREAM.INFO.KV_serviceradar-gnmi-desired",
		"$JS.API.STREAM.INFO.KV_gnmi_block_leases",
		"$JS.API.>",
	} {
		if slices.Contains(edgePerms.PublishAllow, forbiddenHub) {
			t.Errorf("edge gnmi-collector must not contain hub API subject %q", forbiddenHub)
		}
	}

	if !slices.Contains(edgePerms.SubscribeAllow, "serviceradar.control.gnmi.probe.pool-edge-01") {
		t.Errorf("expected pool-scoped probe subject in %v", edgePerms.SubscribeAllow)
	}

	if _, _, err := GNMICollectorPermissions("bad.pool", ""); !errors.Is(err, ErrPoolIDInvalidSubject) {
		t.Errorf("expected ErrPoolIDInvalidSubject, got %v", err)
	}
	if _, _, err := GNMICollectorPermissions("", "bad.domain"); !errors.Is(err, ErrEdgeDomainInvalidSubject) {
		t.Errorf("expected ErrEdgeDomainInvalidSubject, got %v", err)
	}
}

func TestEnsureCollectorCredentialsPreservesExistingAccountAndJetStreamData(t *testing.T) {
	if testing.Short() {
		t.Skip("boots an embedded nats-server")
	}

	t.Setenv(accounts.MaxFileStoreEnv, "30G")
	credsDir := bootstrapLocalCreds(t)
	jwtPath, oldClaims := platformAccountJWT(t, credsDir)
	storeDir := filepath.Join(t.TempDir(), "jetstream")

	withPlatformJetStreamConn(t, credsDir, storeDir, func(platformNC *nats.Conn, _ nats.JetStreamContext, _ *permErrTracker) {
		assertCoreAndPlatformLeafTrapACL(t, platformNC.ConnectedUrl(), credsDir)
	})

	// Simulate an existing Compose volume that predates core.creds and the scoped BMP, syslog, trap, and gNMI credentials.
	for _, name := range []string{"core.creds", "log-collector.creds", "trapd.creds", "bmp-collector.creds", "gnmi-collector.creds"} {
		if err := os.Remove(filepath.Join(credsDir, name)); err != nil {
			t.Fatal(err)
		}
	}

	seedPreUpgradeJetStream(t, credsDir, storeDir)

	// Missing operator seed must fail cleanly rather than rotating the account.
	var out bytes.Buffer
	if err := ensureCollectorCredentials(credsDir, defaultPlatformAccount, "", &out); !errors.Is(err, errCollectorCredsOperatorSeedMissing) {
		t.Fatalf("expected missing operator seed error, got %v", err)
	}

	t.Setenv(natsOperatorSeedEnv, "")
	if err := RunNatsCollectorCreds(&CmdConfig{NATSOutputDir: credsDir, NATSPlatformAccount: defaultPlatformAccount}); err != nil {
		t.Fatalf("RunNatsCollectorCreds: %v", err)
	}

	_, newClaims := platformAccountJWT(t, credsDir)
	if newClaims.Subject != oldClaims.Subject || newClaims.Name != oldClaims.Name {
		t.Fatalf("platform account rotated: %s/%s -> %s/%s", oldClaims.Name, oldClaims.Subject, newClaims.Name, newClaims.Subject)
	}
	if len(newClaims.SigningKeys) != 1 {
		t.Fatalf("expected 1 signing key on updated platform account, got %d", len(newClaims.SigningKeys))
	}

	assertCollectorCredsRerunPreservesJWT(t, credsDir, jwtPath)

	// Restart broker with updated resolver JWTs and verify pre-existing data,
	// existing platform.creds, and newly issued log-collector.creds / trapd.creds.
	withPlatformJetStreamConn(t, credsDir, storeDir, func(platformNC *nats.Conn, platformJS nats.JetStreamContext, _ *permErrTracker) {
		info, err := platformJS.StreamInfo("events")
		if err != nil {
			t.Fatalf("existing events stream lost after migration: %v", err)
		}
		if info.State.Msgs != 1 {
			t.Fatalf("existing events messages = %d, want 1", info.State.Msgs)
		}

		// Connect as newly issued log-collector.creds in the same account.
		logConn, err := nats.Connect(platformNC.ConnectedUrl(), nats.UserCredentials(filepath.Join(credsDir, "log-collector.creds")))
		if err != nil {
			t.Fatalf("connect log-collector.creds: %v", err)
		}
		defer logConn.Close()
		logJS, err := logConn.JetStream()
		if err != nil {
			t.Fatal(err)
		}
		kv, err := logJS.KeyValue("serviceradar-zen-rules")
		if err != nil {
			t.Fatalf("log-collector opens rule bucket: %v", err)
		}
		entry, err := kv.Get("zen/rulesets/events/logs.syslog.json")
		if err != nil || string(entry.Value()) != `{"digest":"sha256:pre-upgrade"}` {
			t.Fatalf("log-collector read rule bucket: %v %q", err, entry)
		}
		if _, err := logJS.Publish("logs.normalized.syslog", []byte("post-upgrade-syslog")); err != nil {
			t.Fatalf("log-collector publish normalized syslog: %v", err)
		}

		// Connect as newly issued trapd.creds in the same account.
		trapConn, err := nats.Connect(platformNC.ConnectedUrl(), nats.UserCredentials(filepath.Join(credsDir, "trapd.creds")))
		if err != nil {
			t.Fatalf("connect trapd.creds: %v", err)
		}
		defer trapConn.Close()
		trapJS, err := trapConn.JetStream()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := trapJS.Publish("traps.snmp.v1.default.b001", []byte("post-upgrade-trap")); err != nil {
			t.Fatalf("trapd publish compressed trap: %v", err)
		}

		trapInfo, err := platformJS.StreamInfo("SNMP_TRAPS")
		if err != nil || trapInfo.State.Msgs != 1 {
			t.Fatalf("SNMP_TRAPS stream after trapd publish: err=%v msgs=%d", err, trapInfo.State.Msgs)
		}

		bmpConn, err := nats.Connect(platformNC.ConnectedUrl(), nats.UserCredentials(filepath.Join(credsDir, "bmp-collector.creds")))
		if err != nil {
			t.Fatal(err)
		}
		defer bmpConn.Close()
		bmpJS, err := bmpConn.JetStream()
		if err != nil {
			t.Fatal(err)
		}
		stream := &nats.StreamConfig{
			Name: "ARANCINI_CAUSAL", Storage: nats.MemoryStorage, MaxBytes: 512 * 1024,
			Subjects: []string{"arancini.updates.>", "arancini.routers.>", "arancini.peers.>"},
		}
		if _, err := bmpJS.AddStream(stream); err != nil {
			t.Fatal(err)
		}
		stream.MaxBytes = 1024 * 1024
		if _, err := bmpJS.UpdateStream(stream); err != nil {
			t.Fatal(err)
		}
		for _, subject := range []string{"arancini.updates.example", "arancini.peers.example", "arancini.routers.example"} {
			if _, err := bmpJS.Publish(subject, []byte{0x08, 0x01}); err != nil {
				t.Fatalf("publish %s: %v", subject, err)
			}
		}

		// Verify existing flow-collector.creds still authenticates to the same account.
		flowConn, err := nats.Connect(platformNC.ConnectedUrl(), nats.UserCredentials(filepath.Join(credsDir, "flow-collector.creds")), nats.Timeout(5*time.Second))
		if err != nil {
			t.Fatalf("existing flow-collector.creds failed after migration: %v", err)
		}
		flowConn.Close()

		assertGNMICollectorLiveACL(t, platformNC.ConnectedUrl(), platformJS, credsDir)

		assertCoreAndPlatformLeafTrapACL(t, platformNC.ConnectedUrl(), credsDir)
	})
}

func assertCoreAndPlatformLeafTrapACL(t *testing.T, serverURL, credsDir string) {
	t.Helper()
	leafSubjects := []string{
		"$JS.edge_example.API.STREAM.INFO.SNMP_TRAPS",
		"$JS.edge_example.API.STREAM.CREATE.SNMP_TRAPS",
	}

	var coreErrs permErrTracker
	coreErrCh := make(chan error, 8)
	coreConn, err := nats.Connect(
		serverURL,
		nats.UserCredentials(filepath.Join(credsDir, "core.creds")),
		nats.ErrorHandler(func(_ *nats.Conn, _ *nats.Subscription, e error) {
			coreErrs.record(e)
			select {
			case coreErrCh <- e:
			default:
			}
		}),
	)
	if err != nil {
		t.Fatalf("connect core.creds: %v", err)
	}
	defer coreConn.Close()

	for _, subject := range leafSubjects {
		if err := coreConn.Publish(subject, []byte("{}")); err != nil {
			t.Fatalf("core publish %s: %v", subject, err)
		}
	}
	if err := coreConn.Flush(); err != nil {
		t.Fatalf("core flush: %v", err)
	}
	if waitForAsyncErr(coreErrCh, 200*time.Millisecond) {
		t.Fatalf("core received unexpected permission error: %v", coreErrs.snapshot())
	}

	if sub, err := coreConn.SubscribeSync(leafSubjects[0]); err == nil {
		defer func() { _ = sub.Unsubscribe() }()
		_ = coreConn.Flush()
		if !waitForAsyncErr(coreErrCh, 2*time.Second) || !isPermErr(coreErrs.last()) {
			t.Fatalf("core must not subscribe to %s", leafSubjects[0])
		}
	}

	var webErrs permErrTracker
	webErrCh := make(chan error, 8)
	webConn, err := nats.Connect(
		serverURL,
		nats.UserCredentials(filepath.Join(credsDir, "platform.creds")),
		nats.ErrorHandler(func(_ *nats.Conn, _ *nats.Subscription, e error) {
			webErrs.record(e)
			select {
			case webErrCh <- e:
			default:
			}
		}),
	)
	if err != nil {
		t.Fatalf("connect platform.creds: %v", err)
	}
	defer webConn.Close()

	for _, subject := range leafSubjects {
		if err := webConn.Publish(subject, []byte("{}")); err != nil {
			if isPermErr(err) {
				continue
			}
			t.Fatalf("platform publish %s unexpected error: %v", subject, err)
		}
		if err := webConn.Flush(); err != nil && isPermErr(err) {
			continue
		}
		if !waitForAsyncErr(webErrCh, 2*time.Second) || !isPermErr(webErrs.last()) {
			t.Fatalf("platform.creds (used by web-ng) must be denied publishing to %s", subject)
		}
	}
}

func seedPreUpgradeJetStream(t *testing.T, credsDir, storeDir string) {
	t.Helper()
	withPlatformJetStream(t, credsDir, storeDir, func(js nats.JetStreamContext) {
		if _, err := js.AddStream(&nats.StreamConfig{
			Name:     "events",
			Subjects: []string{"logs.normalized.syslog", "logs.otel", "otel.>"},
			MaxBytes: 16 * 1024 * 1024,
		}); err != nil {
			t.Fatalf("create events stream: %v", err)
		}
		if _, err := js.AddStream(&nats.StreamConfig{
			Name:      "SNMP_TRAPS",
			Subjects:  []string{"traps.snmp.v1.>"},
			Retention: nats.WorkQueuePolicy,
			MaxBytes:  16 * 1024 * 1024,
		}); err != nil {
			t.Fatalf("create SNMP_TRAPS stream: %v", err)
		}
		kv, err := js.CreateKeyValue(&nats.KeyValueConfig{
			Bucket:   "serviceradar-zen-rules",
			MaxBytes: 1024 * 1024,
		})
		if err != nil {
			t.Fatalf("create rule bucket: %v", err)
		}
		if _, err := kv.Put("zen/rulesets/events/logs.syslog.json", []byte(`{"digest":"sha256:pre-upgrade"}`)); err != nil {
			t.Fatalf("seed rule bucket: %v", err)
		}
		if _, err := js.Publish("logs.otel", []byte("pre-upgrade-record")); err != nil {
			t.Fatalf("seed events stream: %v", err)
		}
	})
}

func assertCollectorCredsRerunPreservesJWT(t *testing.T, credsDir, jwtPath string) {
	t.Helper()
	afterFirst, err := os.ReadFile(jwtPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := RunNatsCollectorCreds(&CmdConfig{NATSOutputDir: credsDir, NATSPlatformAccount: defaultPlatformAccount}); err != nil {
		t.Fatalf("second RunNatsCollectorCreds: %v", err)
	}
	afterSecond, err := os.ReadFile(jwtPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(afterFirst, afterSecond) {
		t.Fatal("second RunNatsCollectorCreds modified the account JWT")
	}
}

func assertGNMICollectorLiveACL(t *testing.T, serverURL string, platformJS nats.JetStreamContext, credsDir string) {
	t.Helper()

	if _, err := platformJS.UpdateStream(&nats.StreamConfig{
		Name:     "events",
		Subjects: []string{"logs.normalized.syslog", "logs.otel", "otel.>", "events.>"},
		MaxBytes: 16 * 1024 * 1024,
	}); err != nil {
		t.Fatalf("update events stream: %v", err)
	}
	if _, err := platformJS.AddStream(&nats.StreamConfig{
		Name:     "metrics",
		Subjects: []string{"metrics.v1.>"},
		MaxBytes: 16 * 1024 * 1024,
	}); err != nil {
		t.Fatalf("create metrics stream: %v", err)
	}
	desiredKV, err := platformJS.CreateKeyValue(&nats.KeyValueConfig{
		Bucket:   defaultGNMIDesiredBucket,
		MaxBytes: 1024 * 1024,
	})
	if err != nil {
		t.Fatalf("create desired KV bucket: %v", err)
	}
	if _, err := desiredKV.Put("pool.pool-core-01.target.c3I6c3ludGhldGlj", []byte(`{"revision":1}`)); err != nil {
		t.Fatalf("seed desired KV bucket: %v", err)
	}

	var gnmiErrs permErrTracker
	gnmiErrCh := make(chan error, 8)
	gnmiConn, err := nats.Connect(
		serverURL,
		nats.UserCredentials(filepath.Join(credsDir, "gnmi-collector.creds")),
		nats.ErrorHandler(func(_ *nats.Conn, _ *nats.Subscription, e error) {
			gnmiErrs.record(e)
			select {
			case gnmiErrCh <- e:
			default:
			}
		}),
	)
	if err != nil {
		t.Fatalf("connect gnmi-collector.creds: %v", err)
	}
	defer gnmiConn.Close()

	gnmiJS, err := gnmiConn.JetStream()
	if err != nil {
		t.Fatal(err)
	}

	readDesired, err := gnmiJS.KeyValue(defaultGNMIDesiredBucket)
	if err != nil {
		t.Fatalf("gnmi-collector open desired bucket: %v", err)
	}
	entry, err := readDesired.Get("pool.pool-core-01.target.c3I6c3ludGhldGlj")
	if err != nil || string(entry.Value()) != `{"revision":1}` {
		t.Fatalf("gnmi-collector read desired bucket: err=%v val=%q", err, entry)
	}

	// gnmi-collector must not be able to mutate desired-state KV.
	if err := gnmiConn.Publish("$KV."+defaultGNMIDesiredBucket+".pool.pool-core-01.target.c3I6c3ludGhldGlj", []byte(`{"tampered":true}`)); err == nil {
		_ = gnmiConn.Flush()
		if !waitForAsyncErr(gnmiErrCh, 2*time.Second) || !isPermErr(gnmiErrs.last()) {
			t.Fatal("gnmi-collector must not be permitted to write to desired-state KV")
		}
	}

	leaseKV, err := gnmiJS.CreateKeyValue(&nats.KeyValueConfig{
		Bucket:   defaultGNMILeaseBucket,
		MaxBytes: 1024 * 1024,
	})
	if err != nil {
		t.Fatalf("gnmi-collector create lease bucket: %v", err)
	}
	rev, err := leaseKV.Create("pool.pool-core-01.block.017", []byte(`{"owner_id":"rep-01","fencing_token":1}`))
	if err != nil {
		t.Fatalf("gnmi-collector create lease key: %v", err)
	}
	if _, err := leaseKV.Update("pool.pool-core-01.block.017", []byte(`{"owner_id":"rep-01","fencing_token":2}`), rev); err != nil {
		t.Fatalf("gnmi-collector CAS update lease key: %v", err)
	}

	if _, err := gnmiJS.Publish("metrics.v1.b017.gnmi.default.pool-core-01.c3I6c3ludGhldGlj", []byte("metric-batch")); err != nil {
		t.Fatalf("gnmi-collector publish metric batch: %v", err)
	}
	if _, err := gnmiJS.Publish("events.ocsf.gnmi.v1", []byte(`{"class_uid":1008}`)); err != nil {
		t.Fatalf("gnmi-collector publish OCSF event: %v", err)
	}

	probeSub, err := gnmiConn.SubscribeSync("serviceradar.control.gnmi.probe.pool-core-01")
	if err != nil {
		t.Fatalf("gnmi-collector subscribe probe: %v", err)
	}
	defer func() { _ = probeSub.Unsubscribe() }()
	if err := gnmiConn.Flush(); err != nil {
		t.Fatal(err)
	}
	if waitForAsyncErr(gnmiErrCh, 200*time.Millisecond) {
		t.Fatalf("unexpected gnmi-collector async permission error: %v", gnmiErrs.snapshot())
	}

	// Cross-collector publish must be denied.
	if err := gnmiConn.Publish("logs.normalized.syslog", []byte("cross-publish")); err == nil {
		_ = gnmiConn.Flush()
		if !waitForAsyncErr(gnmiErrCh, 2*time.Second) || !isPermErr(gnmiErrs.last()) {
			t.Fatal("gnmi-collector must be denied publishing logs.normalized.syslog")
		}
	}
}
