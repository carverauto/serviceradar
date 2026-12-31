// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !windows

package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"testing"
)

func enrollment(t *testing.T, mode string) io.Reader {
	t.Helper()
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(123)}
	cert, err := x509.CreateCertificate(rand.Reader, template, template, pub, key)
	if err != nil {
		t.Fatal(err)
	}
	encodedKey, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	testCert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert})
	files := map[string][]byte{
		"config/config.json":      []byte(`{"agent_id":"test-sensor","partition":"test","component_type":"agent","gateway_addr":"gateway.example.org:50052","gateway_security":{"mode":"` + mode + `"},"nats_url":"nats://bus.example.org"}`),
		"certs/component.pem":     testCert,
		"certs/ca-chain.pem":      testCert,
		"certs/component-key.pem": pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: encodedKey}),
		"config/kv-overrides.env": []byte("SKIP_THIS=1"),
	}
	var b bytes.Buffer
	compressed := gzip.NewWriter(&b)
	archive := tar.NewWriter(compressed)
	for name, data := range files {
		if err := archive.WriteHeader(&tar.Header{Name: "edge-test/" + name, Mode: 0o600, Size: int64(len(data))}); err != nil {
			t.Fatal(err)
		}
		if _, err := archive.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	if err := compressed.Close(); err != nil {
		t.Fatal(err)
	}
	return &b
}

func TestImportEnrollment(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "config")
	snapshot := filepath.Join(root, "collector", "latest.json")
	args := []string{"--host-ip", "192.0.2.14", "--snapshot", snapshot}
	if err := importEnrollment(root, args, enrollment(t, "plaintext")); !errors.Is(err, errBadEnrollment) {
		t.Fatalf("non-mTLS accepted: %v", err)
	}
	if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("invalid bundle left state: %v", err)
	}
	if err := importEnrollment(root, args, enrollment(t, "mtls")); err != nil {
		t.Fatal(err)
	}
	read := func(name string) []byte {
		t.Helper()
		path := filepath.Join(dir, name)
		info, err := os.Stat(path)
		if err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("expected private file %s: %v", name, err)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	var c map[string]any
	if err := json.Unmarshal(read("agent.json"), &c); err != nil {
		t.Fatal(err)
	}
	security, _ := c["gateway_security"].(map[string]any)
	if c["agent_id"] != "test-sensor" || c["host_ip"] != args[1] || c["gateway_addr"] != "127.0.0.1:50052" ||
		security["role"] != "agent" || security["server_name"] != "agent-gateway.serviceradar" || security["cert_dir"] != filepath.Join(dir, "certs") ||
		c["nats_url"] != nil {
		t.Fatal("incorrect local identity or gateway settings")
	}
	if got := string(read("checkers/workload-identity-snapshot.path")); got != snapshot {
		t.Fatalf("wrong snapshot path %q", got)
	}
	original := read("certs/component-key.pem")
	if err := importEnrollment(root, args, enrollment(t, "mtls")); !errors.Is(err, errConfigExists) {
		t.Fatalf("second import not refused: %v", err)
	}
	if !bytes.Equal(read("certs/component-key.pem"), original) {
		t.Fatal("existing enrollment overwritten")
	}
}
