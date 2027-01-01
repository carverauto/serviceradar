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
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
)

func freeTCPAddr(t *testing.T) string {
	t.Helper()
	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen ephemeral: %v", err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	return addr
}

func baseValidConfigMap(storeDir, localAddr, monitorAddr string) map[string]any {
	return map[string]any{
		"server_name":          "nats-edge-site-alpha",
		"jetstream_domain":     "edge_site_alpha",
		"local_listen":         localAddr,
		"monitor_listen":       monitorAddr,
		"store_dir":            storeDir,
		"upstream_url":         "tls://nats-hub.example.test:7422",
		"jetstream_max_memory": "64MiB",
		"jetstream_max_file":   "256MiB",
		"deny_exports":         []string{"metrics.>"},
	}
}

func mustJSON(t *testing.T, v any) []byte {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("marshal json: %v", err)
	}
	return data
}

func TestParseAndValidateConfigRejections(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(m map[string]any)
		raw    string
		want   string
	}{
		{
			name: "empty body",
			raw:  "   ",
			want: "empty",
		},
		{
			name: "unknown field",
			mutate: func(m map[string]any) {
				m["unexpected_option"] = true
			},
			want: "unknown field",
		},
		{
			name: "trailing JSON",
			raw:  `{"server_name":"a","jetstream_domain":"b","upstream_url":"nats://127.0.0.1:7422","jetstream_max_memory":1,"jetstream_max_file":1} {}`,
			want: "single object",
		},
		{
			name: "zero max memory",
			mutate: func(m map[string]any) {
				m["jetstream_max_memory"] = 0
			},
			want: "greater than zero",
		},
		{
			name: "negative max file",
			mutate: func(m map[string]any) {
				m["jetstream_max_file"] = "-10G"
			},
			want: "invalid size",
		},
		{
			name: "unlimited max file",
			mutate: func(m map[string]any) {
				m["jetstream_max_file"] = "unlimited"
			},
			want: "unlimited",
		},
		{
			name: "missing max memory",
			mutate: func(m map[string]any) {
				delete(m, "jetstream_max_memory")
			},
			want: "jetstream_max_memory",
		},
		{
			name: "non-loopback monitor rejected by default",
			mutate: func(m map[string]any) {
				m["monitor_listen"] = "0.0.0.0:8222"
			},
			want: "loopback",
		},
		{
			name: "upstream userinfo rejected",
			mutate: func(m map[string]any) {
				m["upstream_url"] = "tls://user:secret@nats-hub.example.test:7422"
			},
			want: "userinfo",
		},
		{
			name: "mixed cert_file and key_pem rejected",
			mutate: func(m map[string]any) {
				m["local_tls"] = map[string]any{
					"cert_file": "/etc/example/cert.pem",
					"key_pem":   "SYNTHETIC-KEY-MATERIAL",
				}
			},
			want: "cannot mix cert_file with key_pem",
		},
		{
			name: "partial cert_pem without key_pem rejected",
			mutate: func(m map[string]any) {
				m["upstream_tls"] = map[string]any{
					"cert_pem": "SYNTHETIC-CERT-MATERIAL",
				}
			},
			want: "both cert_pem and key_pem",
		},
		{
			name: "mixed ca_file and ca_pem rejected",
			mutate: func(m map[string]any) {
				m["local_tls"] = map[string]any{
					"ca_file": "/etc/example/ca.pem",
					"ca_pem":  "SYNTHETIC-CA",
				}
			},
			want: "both ca_file and ca_pem",
		},
		{
			name: "creds_content and creds_file conflict",
			mutate: func(m map[string]any) {
				m["creds_content"] = "SYNTHETIC-CREDS-CONTENT"
				m["creds_file"] = "/etc/example/account.creds"
			},
			want: "cannot both be set",
		},
		{
			name: "mqtt plaintext requires explicit override",
			mutate: func(m map[string]any) {
				m["mqtt"] = map[string]any{
					"enabled": true,
					"port":    1883,
					"tls":     false,
				}
			},
			want: "allow_insecure_plaintext",
		},
		{
			name: "lame_duck_duration below 30s minimum rejected",
			mutate: func(m map[string]any) {
				m["lame_duck_duration"] = "15s"
			},
			want: "at least 30s",
		},
		{
			name: "lame_duck_grace_period >= duration rejected",
			mutate: func(m map[string]any) {
				m["lame_duck_duration"] = "30s"
				m["lame_duck_grace_period"] = "30s"
			},
			want: "less than lame_duck_duration",
		},
		{
			name: "local_auth_file relative path rejected",
			mutate: func(m map[string]any) {
				m["local_auth_file"] = "etc/serviceradar/local-auth.conf"
			},
			want: "absolute path",
		},
		{
			name: "local_auth_file parent traversal rejected",
			mutate: func(m map[string]any) {
				m["local_auth_file"] = "/etc/serviceradar/../nats/local-auth.conf"
			},
			want: "..",
		},
		{
			name: "local_auth_file quote rejected",
			mutate: func(m map[string]any) {
				m["local_auth_file"] = `/etc/serviceradar/"local-auth.conf`
			},
			want: "quotes",
		},
		{
			name: "local_auth_file newline rejected",
			mutate: func(m map[string]any) {
				m["local_auth_file"] = "/etc/serviceradar/local-auth.conf\n"
			},
			want: "control characters",
		},
		{
			name: "local_auth_file mutually exclusive with direct_leaf_identities",
			mutate: func(m map[string]any) {
				m["local_auth_file"] = "/etc/serviceradar/managed-components/leaf-a/local-auth.conf"
				m["direct_leaf_identities"] = []map[string]any{
					{
						"component_id": "collector-a",
						"partition_id": "default",
						"scope": map[string]any{
							"publish":   []string{"events.>"},
							"subscribe": []string{"_INBOX.>"},
						},
					},
				}
			},
			want: "cannot both be set",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var raw []byte
			if tc.raw != "" {
				raw = []byte(tc.raw)
			} else {
				m := baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")
				tc.mutate(m)
				raw = mustJSON(t, m)
			}
			_, err := parseAndValidateConfig(raw)
			if err == nil {
				t.Fatalf("expected error containing %q, got nil", tc.want)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("expected error containing %q, got %q", tc.want, err.Error())
			}
		})
	}
}

func TestCanonicalDigestAndRedaction(t *testing.T) {
	m1 := baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")
	m2 := baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")
	m2["debug"] = false

	c1, err := parseAndValidateConfig(mustJSON(t, m1))
	if err != nil {
		t.Fatalf("parse c1: %v", err)
	}
	c2, err := parseAndValidateConfig(mustJSON(t, m2))
	if err != nil {
		t.Fatalf("parse c2: %v", err)
	}

	d1, err := c1.canonicalDigest()
	if err != nil {
		t.Fatalf("digest c1: %v", err)
	}
	d2, err := c2.canonicalDigest()
	if err != nil {
		t.Fatalf("digest c2: %v", err)
	}
	if d1 != d2 {
		t.Fatalf("expected identical digest with default debug=false: %s != %s", d1, d2)
	}

	m2["creds_content"] = "SYNTHETIC-JWT-SEED-000000000000000000"
	c3, err := parseAndValidateConfig(mustJSON(t, m2))
	if err != nil {
		t.Fatalf("parse c3: %v", err)
	}
	d3, err := c3.canonicalDigest()
	if err != nil {
		t.Fatalf("digest c3: %v", err)
	}
	if d3 == d1 {
		t.Fatal("expected creds change to change canonical digest")
	}

	leaked := "boom -----BEGIN PRIVATE KEY-----\nSYNTHETICKEYBODY\n-----END PRIVATE KEY----- token=SYNTHETIC-JWT-SEED-000000000000000000"
	redacted := redactSecrets(leaked, c3.secrets()...)
	if strings.Contains(redacted, "SYNTHETICKEYBODY") || strings.Contains(redacted, "SYNTHETIC-JWT-SEED") {
		t.Fatalf("secret leaked after redaction: %q", redacted)
	}
	if !strings.Contains(redacted, "[REDACTED]") {
		t.Fatalf("expected [REDACTED] placeholder, got %q", redacted)
	}
}

func TestStoreDirSafety(t *testing.T) {
	allowedRoot := filepath.Join(t.TempDir(), "state")
	outsideDir := filepath.Join(t.TempDir(), "outside")
	if err := os.MkdirAll(allowedRoot, 0o750); err != nil {
		t.Fatalf("mkdir allowedRoot: %v", err)
	}
	if err := os.MkdirAll(outsideDir, 0o750); err != nil {
		t.Fatalf("mkdir outsideDir: %v", err)
	}

	// Valid store_dir created at 0750.
	validStore := filepath.Join(allowedRoot, "jetstream")
	if err := ensureStoreDir(validStore, []string{allowedRoot}); err != nil {
		t.Fatalf("expected valid store_dir to succeed: %v", err)
	}
	info, err := os.Stat(validStore)
	if err != nil {
		t.Fatalf("stat validStore: %v", err)
	}
	if info.Mode().Perm()&0o027 != 0 {
		t.Fatalf("expected 0750 or stricter permissions, got %o", info.Mode().Perm())
	}

	// Reject outside root.
	if err := ensureStoreDir(outsideDir, []string{allowedRoot}); err == nil {
		t.Fatal("expected store_dir outside allowed root to be rejected")
	}

	// Reject symlink pointing outside allowed root.
	linkPath := filepath.Join(allowedRoot, "symlink-js")
	if err := os.Symlink(outsideDir, linkPath); err != nil {
		t.Fatalf("symlink: %v", err)
	}
	if err := ensureStoreDir(linkPath, []string{allowedRoot}); err == nil {
		t.Fatal("expected symlinked store_dir to be rejected")
	}

	// Reject overly permissive store_dir.
	worldDir := filepath.Join(allowedRoot, "world-js")
	if err := os.MkdirAll(worldDir, 0o750); err != nil {
		t.Fatalf("mkdir worldDir: %v", err)
	}
	if err := os.Chmod(worldDir, 0o777); err != nil {
		t.Fatalf("chmod worldDir: %v", err)
	}
	if err := ensureStoreDir(worldDir, []string{allowedRoot}); err == nil {
		t.Fatal("expected world-writable store_dir to be rejected")
	}
}

func TestNeedsRestartClassification(t *testing.T) {
	base, err := parseAndValidateConfig(mustJSON(t, baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")))
	if err != nil {
		t.Fatalf("parse base: %v", err)
	}

	// Reloadable changes: debug, creds, deny_exports, upstream_url.
	reloadMap := baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")
	reloadMap["debug"] = true
	reloadMap["creds_content"] = "SYNTHETIC-CREDS"
	reloadMap["deny_exports"] = []string{"metrics.>", "events.>"}
	reloadMap["upstream_url"] = "tls://nats-hub-2.example.test:7422"
	reloadCfg, err := parseAndValidateConfig(mustJSON(t, reloadMap))
	if err != nil {
		t.Fatalf("parse reloadCfg: %v", err)
	}
	if needsRestart(base, reloadCfg) {
		t.Fatal("expected debug/creds/deny_exports/upstream_url changes to live-reload without restart")
	}

	// Structural changes: port, store_dir, domain.
	for name, mutate := range map[string]func(map[string]any){
		"local_listen":     func(m map[string]any) { m["local_listen"] = "127.0.0.1:4223" },
		"monitor_listen":   func(m map[string]any) { m["monitor_listen"] = "127.0.0.1:8223" },
		"store_dir":        func(m map[string]any) { m["store_dir"] = "/var/lib/serviceradar/addons/nats-leaf/js2" },
		"jetstream_domain": func(m map[string]any) { m["jetstream_domain"] = "edge_site_beta" },
		"max_file":         func(m map[string]any) { m["jetstream_max_file"] = "512MiB" },
		"local_auth_file": func(m map[string]any) {
			m["local_auth_file"] = "/etc/serviceradar/managed-components/leaf-a/local-auth.conf"
		},
	} {
		m := baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")
		mutate(m)
		next, err := parseAndValidateConfig(mustJSON(t, m))
		if err != nil {
			t.Fatalf("parse %s: %v", name, err)
		}
		if !needsRestart(base, next) {
			t.Fatalf("expected %s change to require restart", name)
		}
	}
}

func writeFakeNATSStub(t *testing.T, dir, eventsFile string) string {
	t.Helper()
	stubPath := filepath.Join(dir, "nats-server")
	stubScript := fmt.Sprintf(`#!/bin/sh
set -eu
events=%q
if [ "${1:-}" = "--signal" ]; then
  sigarg="${2:-}"
  echo "signal:${sigarg}" >>"$events"
  pid="${sigarg#*=}"
  kill -TERM "$pid" 2>/dev/null || true
  exit 0
fi
if [ "${1:-}" = "-c" ] && [ "${3:-}" = "-t" ]; then
  if grep -q "REJECT_CONFIG" "$2"; then
    echo "parse error near REJECT_CONFIG" >&2
    exit 1
  fi
  echo "validate:ok" >>"$events"
  exit 0
fi
if [ "${1:-}" = "-c" ]; then
  echo "start:$$" >>"$events"
  trap 'echo "reload:$$" >>"$events"' HUP
  trap 'echo "term:$$" >>"$events"; exit 0' TERM INT
  while true; do sleep 0.1; done
fi
exit 2
`, eventsFile)
	if err := os.WriteFile(stubPath, []byte(stubScript), 0o755); err != nil {
		t.Fatalf("write stub: %v", err)
	}
	return stubPath
}

func assertRuntimeModes(t *testing.T, runtimeDir string) {
	t.Helper()
	rtInfo, err := os.Stat(runtimeDir)
	if err != nil || rtInfo.Mode().Perm() != 0o700 {
		t.Fatalf("expected runtimeDir mode 0700, got %v err=%v", rtInfo.Mode().Perm(), err)
	}
	for _, name := range []string{"nats-leaf.conf", "account.creds", "local-cert.pem", "local-key.pem"} {
		info, err := os.Stat(filepath.Join(runtimeDir, "active", name))
		if err != nil {
			t.Fatalf("stat active/%s: %v", name, err)
		}
		if info.Mode().Perm() != 0o600 {
			t.Fatalf("expected active/%s mode 0600, got %o", name, info.Mode().Perm())
		}
	}
}

func mustConfigureAccepted(t *testing.T, ctx context.Context, launcher *Launcher, cfgMap map[string]any) addon.ConfigureResult {
	t.Helper()
	res, err := launcher.Configure(ctx, mustJSON(t, cfgMap))
	if err != nil || !res.Accepted {
		t.Fatalf("Configure failed: res=%+v err=%v", res, err)
	}
	return res
}

func assertHealthState(t *testing.T, launcher *Launcher, ctx context.Context, wantStatus addon.HealthStatus, wantState, wantReady, wantUpstream string) map[string]string {
	t.Helper()
	h, details := launcher.HealthDetails(ctx)
	if h.Status != wantStatus || details["state"] != wantState {
		t.Fatalf("got status=%v state=%q details=%v, want status=%v state=%q", h.Status, details["state"], details, wantStatus, wantState)
	}
	if wantReady != "" && details["jetstream_ready"] != wantReady {
		t.Fatalf("got jetstream_ready=%q, want %q", details["jetstream_ready"], wantReady)
	}
	if wantUpstream != "" && details["upstream_connected"] != wantUpstream {
		t.Fatalf("got upstream_connected=%q, want %q", details["upstream_connected"], wantUpstream)
	}
	return details
}

func TestFakeLauncherLifecycleAndHealthMapping(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell stub test requires POSIX signals")
	}

	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "state")
	storeDir := filepath.Join(allowedRoot, "jetstream")
	runtimeDir := filepath.Join(tmp, "runtime")
	eventsFile := filepath.Join(tmp, "events.log")
	sentinelPath := filepath.Join(storeDir, "sentinel.txt")

	if err := os.MkdirAll(storeDir, 0o750); err != nil {
		t.Fatalf("mkdir storeDir: %v", err)
	}
	if err := os.WriteFile(sentinelPath, []byte("keep-me"), 0o600); err != nil {
		t.Fatalf("write sentinel: %v", err)
	}

	var (
		healthStatus = http.StatusOK
		healthBody   = `{"status":"ok"}`
		leafBody     = `{"leafnodes":0,"leafs":[]}`
		varzBody     = `{"mem":1024,"jetstream":{"stats":{"memory":2048,"storage":4096}}}`
	)
	monSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/healthz":
			w.WriteHeader(healthStatus)
			_, _ = w.Write([]byte(healthBody))
		case "/leafz":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(leafBody))
		case "/varz":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(varzBody))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer monSrv.Close()

	monURL, _ := url.Parse(monSrv.URL)
	localAddr := freeTCPAddr(t)
	monitorAddr := freeTCPAddr(t)
	probeClient := &http.Client{
		Timeout: 2 * time.Second,
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			clone.URL.Scheme = monURL.Scheme
			clone.URL.Host = monURL.Host
			return monSrv.Client().Transport.RoundTrip(clone)
		}),
	}

	launcher := NewLauncher(Options{
		NatsBinary:        writeFakeNATSStub(t, tmp, eventsFile),
		RuntimeDir:        runtimeDir,
		AllowedStoreRoots: []string{allowedRoot},
		StartupTimeout:    5 * time.Second,
		ValidateTimeout:   5 * time.Second,
		HTTPClient:        probeClient,
	})

	ctx := t.Context()
	assertHealthState(t, launcher, ctx, addon.HealthDegraded, "unconfigured", "", "")

	cfgMap := baseValidConfigMap(storeDir, localAddr, monitorAddr)
	cfgMap["creds_content"] = "SYNTHETIC-CREDS-MATERIAL-1234567890"
	cfgMap["local_tls"] = map[string]any{"cert_pem": "SYNTHETIC-CERT", "key_pem": "SYNTHETIC-KEY"}
	res := mustConfigureAccepted(t, ctx, launcher, cfgMap)
	firstPID := launcher.activePID()
	if firstPID == 0 {
		t.Fatal("expected active PID > 0")
	}
	assertRuntimeModes(t, runtimeDir)

	// WAN disconnected while /healthz OK must remain Healthy.
	details := assertHealthState(t, launcher, ctx, addon.HealthHealthy, "running", boolTrue, boolFalse)
	if details["file_store_bytes"] != "4096" || details["memory_store_bytes"] != "2048" {
		t.Fatalf("expected varz store metrics, got %v", details)
	}

	// Health(ctx) must forward the same structured details through the Addon contract.
	addonHealth, err := launcher.Health(ctx)
	if err != nil {
		t.Fatalf("launcher.Health: %v", err)
	}
	if addonHealth.Status != addon.HealthHealthy {
		t.Fatalf("launcher.Health status = %v, want Healthy", addonHealth.Status)
	}
	for k, want := range map[string]string{
		"state":              "running",
		"jetstream_ready":    boolTrue,
		"upstream_connected": boolFalse,
		"store_dir":          storeDir,
		"file_store_bytes":   "4096",
		"memory_store_bytes": "2048",
	} {
		if addonHealth.Details[k] != want {
			t.Fatalf("launcher.Health details[%q] = %q, want %q", k, addonHealth.Details[k], want)
		}
	}

	// Connected upstream reflects upstream_connected=true.
	leafBody = `{"leafnodes":1,"leafs":[{"name":"hub-alpha","ip":"127.0.0.1","port":7422}]}`
	details = assertHealthState(t, launcher, ctx, addon.HealthHealthy, "running", boolTrue, boolTrue)
	if details["leaf_remotes"] != "1" {
		t.Fatalf("expected leaf_remotes=1, got %v", details)
	}

	// Not-ready /healthz reports Degraded.
	healthStatus = http.StatusServiceUnavailable
	healthBody = `{"status":"error","error":"jetstream unavailable"}`
	assertHealthState(t, launcher, ctx, addon.HealthDegraded, "degraded", boolFalse, boolTrue)
	healthStatus = http.StatusOK
	healthBody = `{"status":"ok"}`

	// Identical config digest is a no-op.
	res2 := mustConfigureAccepted(t, ctx, launcher, cfgMap)
	if res2.ConfigHash != res.ConfigHash || launcher.activePID() != firstPID {
		t.Fatalf("no-op Configure mismatch: %+v vs %+v pid=%d", res2, res, launcher.activePID())
	}

	// Invalid config (-t failure) preserves active config and PID.
	badMap := baseValidConfigMap(storeDir, localAddr, monitorAddr)
	badMap["deny_exports"] = []string{"REJECT_CONFIG"}
	badRes, err := launcher.Configure(ctx, mustJSON(t, badMap))
	if err != nil || badRes.Accepted || launcher.activePID() != firstPID {
		t.Fatalf("expected bad config rejected without stopping PID %d: res=%+v pid=%d err=%v", firstPID, badRes, launcher.activePID(), err)
	}

	// Reloadable change triggers SIGHUP without PID change.
	cfgMap["creds_content"] = "SYNTHETIC-CREDS-ROTATED-9999999999"
	reloadRes := mustConfigureAccepted(t, ctx, launcher, cfgMap)
	if reloadRes.ConfigHash == res.ConfigHash || launcher.activePID() != firstPID {
		t.Fatalf("reload failed: res=%+v pid=%d (want %d)", reloadRes, launcher.activePID(), firstPID)
	}

	// Shutdown triggers lame-duck drain, removes runtime secrets, preserves store_dir.
	if err := launcher.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if _, err := os.Stat(runtimeDir); !os.IsNotExist(err) {
		t.Fatalf("expected runtimeDir removed on Shutdown, got err=%v", err)
	}
	if data, err := os.ReadFile(sentinelPath); err != nil || string(data) != "keep-me" {
		t.Fatalf("expected store_dir sentinel preserved, got %q err=%v", string(data), err)
	}
	eventsBytes, err := os.ReadFile(eventsFile)
	if err != nil {
		t.Fatalf("read events: %v", err)
	}
	events := string(eventsBytes)
	if !strings.Contains(events, fmt.Sprintf("reload:%d", firstPID)) || !strings.Contains(events, fmt.Sprintf("signal:ldm=%d", firstPID)) {
		t.Fatalf("expected reload and ldm signals in events: %s", events)
	}
}

func TestRenderAndRuntimeLocalAuthFile(t *testing.T) {
	tmp := t.TempDir()
	authPath := filepath.Join(tmp, "local-auth.conf")
	if err := os.WriteFile(authPath, []byte("accounts: { EDGE: { jetstream: enabled } }\n"), 0o640); err != nil {
		t.Fatalf("write local-auth.conf: %v", err)
	}

	m := baseValidConfigMap("/var/lib/serviceradar/addons/nats-leaf/jetstream", "127.0.0.1:4222", "127.0.0.1:8222")
	m["local_auth_file"] = authPath
	m["direct_leaf_identities"] = []any{}
	m["verify_and_map"] = false
	m["local_tls"] = map[string]any{
		"ca_file":   "/etc/example/root.pem",
		"cert_file": "/etc/example/component.pem",
		"key_file":  "/etc/example/component-key.pem",
	}

	cfg, err := parseAndValidateConfig(mustJSON(t, m))
	if err != nil {
		t.Fatalf("expected valid config with local_auth_file and empty direct_leaf_identities: %v", err)
	}
	rt := &runtimePaths{
		LocalCAFile:   "/etc/example/root.pem",
		LocalCertFile: "/etc/example/component.pem",
		LocalKeyFile:  "/etc/example/component-key.pem",
	}
	rendered := renderConfig(cfg, rt)
	wantInclude := fmt.Sprintf("include %s", strconv.Quote(authPath))
	tlsEnd := strings.Index(rendered, "verify: true\n}\n")
	includeIdx := strings.Index(rendered, wantInclude)
	jsIdx := strings.Index(rendered, "\njetstream {\n")
	if tlsEnd == -1 || includeIdx == -1 || jsIdx == -1 || includeIdx <= tlsEnd || includeIdx >= jsIdx {
		t.Fatalf("expected %q right after tls block and before jetstream block:\n%s", wantInclude, rendered)
	}

	if err := validateLocalAuthFileRuntime(authPath); err != nil {
		t.Fatalf("expected regular readable local_auth_file to pass: %v", err)
	}
	if err := validateLocalAuthFileRuntime(filepath.Join(tmp, "missing.conf")); err == nil {
		t.Fatal("expected missing local_auth_file to fail")
	}
	if err := validateLocalAuthFileRuntime(tmp); err == nil {
		t.Fatal("expected directory local_auth_file to fail")
	}
	linkPath := filepath.Join(tmp, "link-auth.conf")
	if err := os.Symlink(authPath, linkPath); err != nil {
		t.Fatalf("symlink: %v", err)
	}
	if err := validateLocalAuthFileRuntime(linkPath); err == nil {
		t.Fatal("expected symlink local_auth_file to fail")
	}

	planRT, planFiles, err := buildRuntimePlan(filepath.Join(tmp, "stage"), cfg)
	if err != nil {
		t.Fatalf("buildRuntimePlan with local_auth_file: %v", err)
	}
	if planRT.LocalAuthFile != localAuthFileName {
		t.Fatalf("expected staged include name %q, got %q", localAuthFileName, planRT.LocalAuthFile)
	}
	var stagedAuth, stagedConf bool
	for _, f := range planFiles {
		if f.name == localAuthFileName && strings.Contains(string(f.data), "EDGE") {
			stagedAuth = true
		}
		if f.name == "nats-leaf.conf" && strings.Contains(string(f.data), `include "local-auth.conf"`) {
			stagedConf = true
		}
	}
	if !stagedAuth || !stagedConf {
		t.Fatalf("expected local-auth.conf staged and referenced by nats-leaf.conf (auth=%t conf=%t)", stagedAuth, stagedConf)
	}
}

func TestPortConflictFailsClosed(t *testing.T) {
	occupied, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen occupied: %v", err)
	}
	defer func() { _ = occupied.Close() }()

	_, portStr, _ := net.SplitHostPort(occupied.Addr().String())
	port, _ := strconv.Atoi(portStr)
	if err := checkPortAvailable(t.Context(), "client", fmt.Sprintf("127.0.0.1:%d", port)); err == nil {
		t.Fatal("expected port conflict error on occupied port")
	} else if !strings.Contains(err.Error(), portStr) {
		t.Fatalf("expected conflict error to name port %s, got %q", portStr, err.Error())
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}
