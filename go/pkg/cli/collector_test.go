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
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type syntheticCA struct {
	cert    *x509.Certificate
	key     *ecdsa.PrivateKey
	certPEM []byte
	caFile  string
}

func newSyntheticCA(t *testing.T) *syntheticCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test-root-ca", Organization: []string{"TestOrg"}},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	caFile := filepath.Join(t.TempDir(), "root.pem")
	if err := os.WriteFile(caFile, certPEM, 0o644); err != nil {
		t.Fatal(err)
	}
	return &syntheticCA{cert: cert, key: key, certPEM: certPEM, caFile: caFile}
}

func (ca *syntheticCA) serverTLSCert(t *testing.T) tls.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "127.0.0.1"},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		DNSNames:     []string{"localhost"},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})
	pair, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		t.Fatal(err)
	}
	return pair
}

func (ca *syntheticCA) signCSR(t *testing.T, csrPEM string, serial int64, notBefore, notAfter time.Time) []byte {
	t.Helper()
	block, _ := pem.Decode([]byte(csrPEM))
	if block == nil {
		t.Fatal("failed to decode CSR PEM")
	}
	csr, err := x509.ParseCertificateRequest(block.Bytes)
	if err != nil {
		t.Fatalf("parse CSR: %v", err)
	}
	if err := csr.CheckSignature(); err != nil {
		t.Fatalf("invalid CSR signature: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(serial),
		Subject:      csr.Subject,
		NotBefore:    notBefore,
		NotAfter:     notAfter,
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, csr.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
}

func (ca *syntheticCA) issueClientCert(t *testing.T, dir, certName string, subject pkix.Name, serial int64, notBefore, notAfter time.Time) {
	t.Helper()
	keyPEM, csrPEM, err := generateCollectorKeyAndCSR(subject)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := ca.signCSR(t, string(csrPEM), serial, notBefore, notAfter)
	if err := writeCollectorFilesAtomic(dir, certName, keyPEM, certPEM, ca.certPEM); err != nil {
		t.Fatal(err)
	}
}

func newTestTLSServer(t *testing.T, ca *syntheticCA, requireClientCert bool, handler http.Handler) *httptest.Server {
	t.Helper()
	srv := httptest.NewUnstartedServer(handler)
	tlsCfg := &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{ca.serverTLSCert(t)},
	}
	if requireClientCert {
		pool := x509.NewCertPool()
		pool.AppendCertsFromPEM(ca.certPEM)
		tlsCfg.ClientCAs = pool
		tlsCfg.ClientAuth = tls.RequireAndVerifyClientCert
	}
	srv.TLS = tlsCfg
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv
}

func TestCollectorEnrollKubernetesHappyPath(t *testing.T) {
	ca := newSyntheticCA(t)
	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("synthetic-sa-jwt\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	var gotReq collectorEnrollRequest
	var gotPath string
	srv := newTestTLSServer(t, ca, false, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		if err := json.NewDecoder(r.Body).Decode(&gotReq); err != nil {
			t.Errorf("decode request: %v", err)
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		now := time.Now().UTC()
		certPEM := ca.signCSR(t, gotReq.CSRPEM, 10, now.Add(-time.Minute), now.Add(24*time.Hour))
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(collectorEnrollResponse{
			CollectorID:    "00000000-0000-4000-8000-000000000001",
			ComponentID:    "k8s:test-ns:flow-sa:flow_collector",
			InstanceID:     gotReq.InstanceID,
			Generation:     1,
			CertificatePEM: string(certPEM),
			CAChainPEM:     string(ca.certPEM),
			ExpiresAt:      now.Add(24 * time.Hour).Format(time.RFC3339),
		})
	}))

	outDir := filepath.Join(t.TempDir(), "certs")
	cfg := &CollectorConfig{
		Action:        collectorActionEnroll,
		Mode:          collectorModeKubernetes,
		CollectorType: "flow_collector",
		CoreURL:       srv.URL,
		CAFile:        ca.caFile,
		TokenFile:     tokenFile,
		OutputDir:     outDir,
		InstanceID:    "11111111-2222-4333-8444-555555555555",
		WorkloadName:  "flow-collector-abc",
		Namespace:     "test-ns",
		NodeName:      "test-node",
		PodIP:         "10.244.0.10",
		HostIP:        "198.51.100.10",
		ImageDigest:   "sha256:deadbeef",
		MaxWait:       5 * time.Second,
	}

	if err := RunCollectorEnroll(t.Context(), cfg); err != nil {
		t.Fatalf("RunCollectorEnroll: %v", err)
	}

	if gotPath != collectorEnrollPath {
		t.Fatalf("path = %q, want %q", gotPath, collectorEnrollPath)
	}
	if gotReq.Mode != "kubernetes" || gotReq.CollectorType != "flow_collector" || gotReq.Token != "synthetic-sa-jwt" {
		t.Fatalf("unexpected request identity fields: %+v", gotReq)
	}
	if gotReq.WorkloadName != "flow-collector-abc" || gotReq.Namespace != "test-ns" || gotReq.NodeName != "test-node" || gotReq.PodIP != "10.244.0.10" || gotReq.HostIP != "198.51.100.10" || gotReq.ImageDigest != "sha256:deadbeef" {
		t.Fatalf("unexpected request metadata fields: %+v", gotReq)
	}

	certPath, keyPath, rootPath, chainPath := collectorCertPaths(outDir, "flow_collector")
	leaf, _, err := loadExistingCertPair(outDir, "flow_collector")
	if err != nil {
		t.Fatalf("load enrolled cert pair: %v", err)
	}
	if !strings.HasPrefix(leaf.Subject.CommonName, "collector.flow_collector.111111112222") {
		t.Fatalf("CN = %q, want prefix collector.flow_collector.111111112222", leaf.Subject.CommonName)
	}
	if len(leaf.Subject.OrganizationalUnit) != 1 || leaf.Subject.OrganizationalUnit[0] != "Kubernetes" {
		t.Fatalf("OU = %v, want [Kubernetes]", leaf.Subject.OrganizationalUnit)
	}

	if runtime.GOOS != authOSWindows {
		if info, err := os.Stat(keyPath); err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("key %s perm = %v (err=%v), want 0600", keyPath, info.Mode().Perm(), err)
		}
		for _, p := range []string{certPath, rootPath, chainPath} {
			if info, err := os.Stat(p); err != nil || info.Mode().Perm() != 0o644 {
				t.Fatalf("file %s perm = %v (err=%v), want 0644", p, info.Mode().Perm(), err)
			}
		}
	}
}

func TestCollectorEnrollRejectsInsecureRemoteURL(t *testing.T) {
	if _, err := normalizeCollectorCoreURL("http://core.example.com"); !errors.Is(err, errCollectorInsecureURL) {
		t.Fatalf("expected insecure URL error, got %v", err)
	}
	for _, allowed := range []string{"https://core.example.com", "http://127.0.0.1:8090", "http://localhost:8090", "http://[::1]:8090"} {
		if _, err := normalizeCollectorCoreURL(allowed); err != nil {
			t.Fatalf("expected %s to be allowed, got %v", allowed, err)
		}
	}
}

func TestCollectorEnrollRetriesTransientErrors(t *testing.T) {
	ca := newSyntheticCA(t)
	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("token-v1"), 0o600); err != nil {
		t.Fatal(err)
	}

	var attempts atomic.Int32
	var lastToken string
	srv := newTestTLSServer(t, ca, false, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := attempts.Add(1)
		var req collectorEnrollRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		lastToken = req.Token
		if n < 3 {
			if n == 2 {
				_ = os.WriteFile(tokenFile, []byte("token-v2"), 0o600)
			}
			w.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(w).Encode(collectorErrorResponse{Error: "starting_up"})
			return
		}
		now := time.Now().UTC()
		certPEM := ca.signCSR(t, req.CSRPEM, 11, now.Add(-time.Minute), now.Add(24*time.Hour))
		_ = json.NewEncoder(w).Encode(collectorEnrollResponse{
			CollectorID:    "c1",
			InstanceID:     req.InstanceID,
			Generation:     1,
			CertificatePEM: string(certPEM),
			CAChainPEM:     string(ca.certPEM),
			ExpiresAt:      now.Add(24 * time.Hour).Format(time.RFC3339),
		})
	}))

	cfg := &CollectorConfig{
		Action:        collectorActionEnroll,
		Mode:          collectorModeKubernetes,
		CollectorType: "trapd",
		CoreURL:       srv.URL,
		CAFile:        ca.caFile,
		TokenFile:     tokenFile,
		OutputDir:     filepath.Join(t.TempDir(), "certs"),
		InstanceID:    "pod-uid-retry",
	}
	policy := collectorRetryPolicy{initialDelay: 5 * time.Millisecond, maxDelay: 15 * time.Millisecond, maxWait: 2 * time.Second}
	if err := runCollectorEnrollWithPolicy(t.Context(), cfg, policy); err != nil {
		t.Fatalf("expected eventual success, got %v", err)
	}
	if got := attempts.Load(); got != 3 {
		t.Fatalf("attempts = %d, want 3", got)
	}
	if lastToken != "token-v2" {
		t.Fatalf("last token = %q, want token-v2 (re-read on retry)", lastToken)
	}
}

func TestCollectorEnrollFastFailsOnAuthErrors(t *testing.T) {
	cases := []struct {
		name   string
		status int
		code   string
	}{
		{"collector_revoked", http.StatusForbidden, "collector_revoked"},
		{"instance_revoked", http.StatusForbidden, "instance_revoked"},
		{"unauthorized_service_account", http.StatusForbidden, "unauthorized_service_account"},
		{"unauthorized_401", http.StatusUnauthorized, "invalid_token"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ca := newSyntheticCA(t)
			var attempts atomic.Int32
			srv := newTestTLSServer(t, ca, false, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				attempts.Add(1)
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				_ = json.NewEncoder(w).Encode(collectorErrorResponse{Error: tc.code})
			}))

			cfg := &CollectorConfig{
				Action:        collectorActionEnroll,
				Mode:          collectorModeToken,
				CollectorType: "bmp",
				CoreURL:       srv.URL,
				CAFile:        ca.caFile,
				Token:         "synthetic-bootstrap-token",
				OutputDir:     filepath.Join(t.TempDir(), "certs"),
			}
			policy := collectorRetryPolicy{initialDelay: 5 * time.Millisecond, maxDelay: 10 * time.Millisecond, maxWait: time.Second}
			err := runCollectorEnrollWithPolicy(t.Context(), cfg, policy)
			if err == nil {
				t.Fatal("expected fast-fail error, got nil")
			}
			if attempts.Load() != 1 {
				t.Fatalf("attempts = %d, want 1 (must not retry %d)", attempts.Load(), tc.status)
			}
			if !strings.Contains(err.Error(), tc.code) {
				t.Fatalf("error %q does not contain %q", err.Error(), tc.code)
			}
		})
	}
}

func TestCollectorEnrollSkipIfValidAndTokenInstanceID(t *testing.T) {
	ca := newSyntheticCA(t)
	var hits atomic.Int32
	srv := newTestTLSServer(t, ca, false, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		var req collectorEnrollRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		now := time.Now().UTC()
		certPEM := ca.signCSR(t, req.CSRPEM, int64(hits.Load()+20), now.Add(-time.Minute), now.Add(24*time.Hour))
		_ = json.NewEncoder(w).Encode(collectorEnrollResponse{
			CollectorID:    "c2",
			InstanceID:     req.InstanceID,
			Generation:     1,
			CertificatePEM: string(certPEM),
			CAChainPEM:     string(ca.certPEM),
			ExpiresAt:      now.Add(24 * time.Hour).Format(time.RFC3339),
		})
	}))

	outDir := filepath.Join(t.TempDir(), "compose-certs")
	cfg := &CollectorConfig{
		Action:        collectorActionEnroll,
		Mode:          collectorModeToken,
		CollectorType: "gnmi",
		CoreURL:       srv.URL,
		CAFile:        ca.caFile,
		Token:         "synthetic-token",
		OutputDir:     outDir,
		SkipIfValid:   true,
		MaxWait:       2 * time.Second,
	}

	// First run enrolls and persists .instance-id.
	if err := RunCollectorEnroll(t.Context(), cfg); err != nil {
		t.Fatalf("first enroll: %v", err)
	}
	if hits.Load() != 1 {
		t.Fatalf("hits after first enroll = %d, want 1", hits.Load())
	}
	idBytes, err := os.ReadFile(filepath.Join(outDir, collectorInstanceIDFile))
	if err != nil || strings.TrimSpace(string(idBytes)) == "" {
		t.Fatalf("expected persisted .instance-id, got err=%v val=%q", err, string(idBytes))
	}
	leaf, _, err := loadExistingCertPair(outDir, "gnmi")
	if err != nil {
		t.Fatal(err)
	}
	if len(leaf.Subject.OrganizationalUnit) != 1 || leaf.Subject.OrganizationalUnit[0] != "DockerCompose" {
		t.Fatalf("OU = %v, want [DockerCompose]", leaf.Subject.OrganizationalUnit)
	}

	// Second run skips while > 1/3 lifetime remains.
	if err := RunCollectorEnroll(t.Context(), cfg); err != nil {
		t.Fatalf("second enroll (skip): %v", err)
	}
	if hits.Load() != 1 {
		t.Fatalf("hits after skip-if-valid = %d, want 1", hits.Load())
	}

	// Replace with a near-expiry cert (< 1/3 lifetime remaining) and verify re-enrollment occurs.
	now := time.Now().UTC()
	ca.issueClientCert(t, outDir, "gnmi", leaf.Subject, 99, now.Add(-20*time.Hour), now.Add(4*time.Hour))
	if err := RunCollectorEnroll(t.Context(), cfg); err != nil {
		t.Fatalf("third enroll (near expiry): %v", err)
	}
	if hits.Load() != 2 {
		t.Fatalf("hits after near-expiry cert = %d, want 2", hits.Load())
	}
}

func TestComputeRenewalTimeTwoThirds(t *testing.T) {
	notBefore := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	notAfter := notBefore.Add(24 * time.Hour)

	exact := computeRenewalTime(notBefore, notAfter, false)
	want := notBefore.Add(16 * time.Hour)
	if !exact.Equal(want) {
		t.Fatalf("exact renewal = %v, want %v", exact, want)
	}

	for range 20 {
		jittered := computeRenewalTime(notBefore, notAfter, true)
		if jittered.Before(want.Add(-5*time.Minute)) || jittered.After(want.Add(5*time.Minute)) {
			t.Fatalf("jittered renewal %v outside +/-5m window around %v", jittered, want)
		}
	}
}

func TestCollectorRenewMTLSAndAtomicSwap(t *testing.T) {
	ca := newSyntheticCA(t)
	certDir := filepath.Join(t.TempDir(), "certs")
	now := time.Now().UTC()
	subject := buildCollectorSubject("log_collector", "pod-uid-1234", collectorModeKubernetes)
	// Issued 18h ago with 24h lifetime -> already past 2/3 lifetime (16h), so renew fires immediately.
	ca.issueClientCert(t, certDir, "log_collector", subject, 50, now.Add(-18*time.Hour), now.Add(6*time.Hour))

	origLeaf, _, err := loadExistingCertPair(certDir, "log_collector")
	if err != nil {
		t.Fatal(err)
	}

	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("fresh-sa-token"), 0o600); err != nil {
		t.Fatal(err)
	}

	var gotReq collectorRenewRequest
	var gotClientSerial *big.Int
	done := make(chan struct{})
	srv := newTestTLSServer(t, ca, true, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != collectorRenewPath {
			http.Error(w, "wrong path", http.StatusNotFound)
			return
		}
		if r.TLS == nil || len(r.TLS.PeerCertificates) == 0 {
			http.Error(w, "missing client cert", http.StatusUnauthorized)
			return
		}
		gotClientSerial = r.TLS.PeerCertificates[0].SerialNumber
		if err := json.NewDecoder(r.Body).Decode(&gotReq); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		tNow := time.Now().UTC()
		certPEM := ca.signCSR(t, gotReq.CSRPEM, 51, tNow.Add(-time.Minute), tNow.Add(24*time.Hour))
		_ = json.NewEncoder(w).Encode(collectorRenewResponse{
			CertificatePEM: string(certPEM),
			CAChainPEM:     string(ca.certPEM),
			ExpiresAt:      tNow.Add(24 * time.Hour).Format(time.RFC3339),
			Generation:     1,
		})
		close(done)
	}))

	// Use an unreachable PID file? Better: verify reload warning path is non-fatal when file missing,
	// or signal self on non-windows with SIGUSR1? No, stick to invalid/nonexistent PID file for safety
	// and verify serial swap + permissions cleanly. Wait: verify pid file parsing error never aborts swap.
	pidFile := filepath.Join(t.TempDir(), "missing.pid")
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()

	cfg := &CollectorConfig{
		Action:        collectorActionRenew,
		CoreURL:       srv.URL,
		CAFile:        ca.caFile,
		OutputDir:     certDir,
		CertName:      "log_collector",
		TokenFile:     tokenFile,
		InstanceID:    "pod-uid-1234",
		PodIP:         "10.244.0.11",
		HostIP:        "198.51.100.11",
		ReloadPIDFile: pidFile,
		ReloadSignal:  "SIGHUP",
	}
	if runtime.GOOS == authOSWindows {
		cfg.ReloadPIDFile = ""
	}

	errCh := make(chan error, 1)
	go func() {
		errCh <- runCollectorRenewWithPolicy(ctx, cfg, collectorRetryPolicy{initialDelay: 5 * time.Millisecond, maxDelay: 20 * time.Millisecond})
	}()

	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for renewal request")
	}

	// Wait briefly for atomic file swap to finish before cancelling.
	deadline := time.Now().Add(2 * time.Second)
	for {
		newLeaf, _, loadErr := loadExistingCertPair(certDir, "log_collector")
		if loadErr == nil && newLeaf.SerialNumber.Cmp(big.NewInt(51)) == 0 {
			if newLeaf.Subject.CommonName != origLeaf.Subject.CommonName {
				t.Fatalf("renewed CN = %q, want %q", newLeaf.Subject.CommonName, origLeaf.Subject.CommonName)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("certificate was not swapped to serial 51 (last err: %v)", loadErr)
		}
		time.Sleep(10 * time.Millisecond)
	}

	cancel()
	if err := <-errCh; err != nil {
		t.Fatalf("runCollectorRenewWithPolicy returned error on cancel: %v", err)
	}

	if gotClientSerial.Cmp(big.NewInt(50)) != 0 {
		t.Fatalf("mTLS client cert serial = %v, want 50", gotClientSerial)
	}
	if gotReq.Token != "fresh-sa-token" || gotReq.InstanceID != "pod-uid-1234" || gotReq.PodIP != "10.244.0.11" || gotReq.HostIP != "198.51.100.11" {
		t.Fatalf("unexpected renew payload: %+v", gotReq)
	}
	if runtime.GOOS != authOSWindows {
		_, keyPath, _, _ := collectorCertPaths(certDir, "log_collector")
		if info, err := os.Stat(keyPath); err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("renewed key perm = %v (err=%v), want 0600", info.Mode().Perm(), err)
		}
	}
}

func TestCollectorRenewFastFailsOnRevoked(t *testing.T) {
	ca := newSyntheticCA(t)
	certDir := filepath.Join(t.TempDir(), "certs")
	now := time.Now().UTC()
	subject := buildCollectorSubject("bmp", "pod-uid-revoked", collectorModeKubernetes)
	ca.issueClientCert(t, certDir, "bmp", subject, 60, now.Add(-18*time.Hour), now.Add(6*time.Hour))

	var attempts atomic.Int32
	srv := newTestTLSServer(t, ca, true, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		attempts.Add(1)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusForbidden)
		_ = json.NewEncoder(w).Encode(collectorErrorResponse{Error: "collector_revoked"})
	}))

	cfg := &CollectorConfig{
		Action:    collectorActionRenew,
		CoreURL:   srv.URL,
		CAFile:    ca.caFile,
		OutputDir: certDir,
		CertName:  "bmp",
	}
	err := runCollectorRenewWithPolicy(t.Context(), cfg, collectorRetryPolicy{initialDelay: 5 * time.Millisecond, maxDelay: 10 * time.Millisecond})
	if err == nil {
		t.Fatal("expected fast-fail error on 403 collector_revoked, got nil")
	}
	if attempts.Load() != 1 {
		t.Fatalf("attempts = %d, want 1", attempts.Load())
	}
	if !strings.Contains(err.Error(), "collector_revoked") {
		t.Fatalf("error %q missing collector_revoked", err.Error())
	}

	// Existing certificate must remain intact on disk.
	leaf, _, loadErr := loadExistingCertPair(certDir, "bmp")
	if loadErr != nil || leaf.SerialNumber.Cmp(big.NewInt(60)) != 0 {
		t.Fatalf("existing cert was modified after failed renewal: err=%v serial=%v", loadErr, leaf.SerialNumber)
	}
}

func TestSendReloadSignalInvalidPIDFile(t *testing.T) {
	pidFile := filepath.Join(t.TempDir(), "bad.pid")
	if err := os.WriteFile(pidFile, []byte("not-a-pid"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := sendReloadSignal(pidFile, "SIGHUP"); err == nil {
		t.Fatal("expected error for non-numeric PID file")
	}

	zeroFile := filepath.Join(t.TempDir(), "zero.pid")
	if err := os.WriteFile(zeroFile, []byte(strconv.Itoa(0)), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := sendReloadSignal(zeroFile, "SIGHUP"); err == nil {
		t.Fatal("expected error for zero PID")
	}
}
