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
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/bazelbuild/rules_go/go/runfiles"
	"github.com/carverauto/serviceradar/go/pkg/addon"
)

var testNATSBinaryRlocation string

func resolveTestNATSBinary(t *testing.T) string {
	t.Helper()
	if testNATSBinaryRlocation == "" {
		t.Skip("testNATSBinaryRlocation not wired")
	}
	path, err := runfiles.Rlocation(testNATSBinaryRlocation)
	if err != nil {
		t.Fatalf("resolve runfile %q: %v", testNATSBinaryRlocation, err)
	}
	return path
}

type syntheticCertPair struct {
	caPEM   string
	certPEM string
	keyPEM  string
}

func generateSyntheticCerts(t *testing.T, cn string) syntheticCertPair {
	t.Helper()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen ca key: %v", err)
	}
	now := time.Now().UTC()
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "synthetic-ca.example.test"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("create ca cert: %v", err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatalf("parse ca cert: %v", err)
	}

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen leaf key: %v", err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: cn},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(24 * time.Hour),
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		DNSNames:     []string{"localhost", cn},
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("create leaf cert: %v", err)
	}
	keyDER, err := x509.MarshalECPrivateKey(leafKey)
	if err != nil {
		t.Fatalf("marshal leaf key: %v", err)
	}

	return syntheticCertPair{
		caPEM:   string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})),
		certPEM: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER})),
		keyPEM:  string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})),
	}
}

func TestRealNATSLeafLifecycle(t *testing.T) {
	natsBin := resolveTestNATSBinary(t)

	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "state")
	storeDir := filepath.Join(allowedRoot, "jetstream")
	runtimeDir := filepath.Join(tmp, "runtime")

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen client port: %v", err)
	}
	localAddr := ln.Addr().String()
	_ = ln.Close()

	mln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen monitor port: %v", err)
	}
	monitorAddr := mln.Addr().String()
	_ = mln.Close()

	uln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen unused upstream port: %v", err)
	}
	unusedUpstream := "tls://" + uln.Addr().String()
	_ = uln.Close()

	certs1 := generateSyntheticCerts(t, "leaf-alpha.example.test")
	certs2 := generateSyntheticCerts(t, "leaf-alpha-rotated.example.test")

	launcher := NewLauncher(Options{
		NatsBinary:        natsBin,
		RuntimeDir:        runtimeDir,
		AllowedStoreRoots: []string{allowedRoot},
		StartupTimeout:    15 * time.Second,
		ValidateTimeout:   10 * time.Second,
	})

	ctx := context.Background()
	cfg := map[string]any{
		"server_name":            "nats-edge-site-alpha",
		"jetstream_domain":       "edge_site_alpha",
		"local_listen":           localAddr,
		"monitor_listen":         monitorAddr,
		"store_dir":              storeDir,
		"upstream_url":           unusedUpstream,
		"jetstream_max_memory":   "32MiB",
		"jetstream_max_file":     "128MiB",
		"lame_duck_duration":     "30s",
		"lame_duck_grace_period": "5s",
		"require_hybrid_kex":     false,
		"verify_and_map":         false,
		"local_tls": map[string]any{
			"ca_pem":   certs1.caPEM,
			"cert_pem": certs1.certPEM,
			"key_pem":  certs1.keyPEM,
		},
		"upstream_tls": map[string]any{
			"ca_pem":   certs1.caPEM,
			"cert_pem": certs1.certPEM,
			"key_pem":  certs1.keyPEM,
		},
	}

	raw, _ := json.Marshal(cfg)
	res, err := launcher.Configure(ctx, raw)
	if err != nil || !res.Accepted {
		t.Fatalf("initial Configure failed: res=%+v err=%v", res, err)
	}
	defer func() { _ = launcher.Shutdown(ctx) }()

	pid1 := launcher.activePID()
	if pid1 == 0 {
		t.Fatal("expected running nats-server PID")
	}

	// WAN disconnected must still report HealthHealthy with jetstream_ready=true.
	h, details, err := launcher.HealthDetails(ctx)
	if err != nil {
		t.Fatalf("HealthDetails: %v", err)
	}
	if h.Status != addon.HealthHealthy || details["jetstream_ready"] != "true" || details["upstream_connected"] != "false" {
		t.Fatalf("unexpected health while upstream unreachable: %+v details=%v", h, details)
	}

	// No-op digest leaves PID unchanged.
	noopRes, err := launcher.Configure(ctx, raw)
	if err != nil || !noopRes.Accepted || noopRes.ConfigHash != res.ConfigHash || launcher.activePID() != pid1 {
		t.Fatalf("no-op failed: res=%+v pid=%d err=%v", noopRes, launcher.activePID(), err)
	}

	// Live cert rotation reloads via SIGHUP without changing PID.
	cfg["local_tls"] = map[string]any{
		"ca_pem":   certs2.caPEM,
		"cert_pem": certs2.certPEM,
		"key_pem":  certs2.keyPEM,
	}
	raw2, _ := json.Marshal(cfg)
	reloadRes, err := launcher.Configure(ctx, raw2)
	if err != nil || !reloadRes.Accepted || launcher.activePID() != pid1 {
		t.Fatalf("live reload failed: res=%+v pid=%d (want %d) err=%v", reloadRes, launcher.activePID(), pid1, err)
	}

	// Invalid config rejected by real nats-server -t without leaking key PEM or killing process.
	cfgBad := map[string]any{}
	for k, v := range cfg {
		cfgBad[k] = v
	}
	cfgBad["upstream_tls"] = map[string]any{
		"ca_pem":   certs2.caPEM,
		"cert_pem": certs2.certPEM,
		"key_pem":  "NOT-A-REAL-KEY-VALUE-SYNTHETIC",
	}
	rawBad, _ := json.Marshal(cfgBad)
	badRes, err := launcher.Configure(ctx, rawBad)
	if err != nil || badRes.Accepted {
		t.Fatalf("expected invalid TLS key rejected by nats-server -t: res=%+v err=%v", badRes, err)
	}
	if strings.Contains(badRes.Error, "NOT-A-REAL-KEY-VALUE-SYNTHETIC") {
		t.Fatalf("secret leaked in validation error: %q", badRes.Error)
	}
	if launcher.activePID() != pid1 {
		t.Fatalf("expected active PID %d preserved after failed -t validation, got %d", pid1, launcher.activePID())
	}

	// Persist a sentinel in store_dir and trigger structural restart.
	sentinel := filepath.Join(storeDir, "persist-marker")
	if err := os.WriteFile(sentinel, []byte("survives-restart"), 0o600); err != nil {
		t.Fatalf("write sentinel: %v", err)
	}
	cfg["jetstream_domain"] = "edge_site_alpha_v2"
	rawRestart, _ := json.Marshal(cfg)
	restartRes, err := launcher.Configure(ctx, rawRestart)
	if err != nil || !restartRes.Accepted {
		t.Fatalf("restart Configure failed: res=%+v err=%v", restartRes, err)
	}
	if launcher.activePID() == pid1 {
		t.Fatalf("expected new PID after non-reloadable jetstream_domain change")
	}

	// Shutdown cleans runtime dir and preserves store_dir sentinel.
	if err := launcher.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if _, err := os.Stat(runtimeDir); !os.IsNotExist(err) {
		t.Fatalf("expected runtime dir removed after Shutdown, got err=%v", err)
	}
	if data, err := os.ReadFile(sentinel); err != nil || string(data) != "survives-restart" {
		t.Fatalf("expected store_dir sentinel preserved, got %q err=%v", string(data), err)
	}

	// Port conflict fails closed when a second launcher tries to bind an occupied port.
	blocker, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen blocker: %v", err)
	}
	defer blocker.Close()

	cfg["local_listen"] = blocker.Addr().String()
	launcher2 := NewLauncher(Options{
		NatsBinary:        natsBin,
		RuntimeDir:        filepath.Join(tmp, "runtime2"),
		AllowedStoreRoots: []string{allowedRoot},
		StartupTimeout:    5 * time.Second,
		ValidateTimeout:   5 * time.Second,
	})
	rawConflict, _ := json.Marshal(cfg)
	conflictRes, err := launcher2.Configure(ctx, rawConflict)
	if err != nil || conflictRes.Accepted {
		t.Fatalf("expected port conflict failure, got res=%+v err=%v", conflictRes, err)
	}
	if !strings.Contains(conflictRes.Error, "port conflict") {
		t.Fatalf("expected descriptive port conflict error, got %q", conflictRes.Error)
	}
}
