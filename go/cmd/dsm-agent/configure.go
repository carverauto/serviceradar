// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//go:build !windows

package main

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/edgeonboarding"
)

var (
	errConfigExists  = errors.New("an enrollment already exists, refusing to replace it")
	errBadEnrollment = errors.New("expected an agent enrollment with mTLS credentials")
	errConfigArgs    = errors.New("expected configure --host-ip <NAS address> [--snapshot <absolute path>] with a bundle on stdin")
)

func configure(args []string) error {
	return importEnrollment(private, args, os.Stdin)
}

// The local stack always serves the gateway on loopback. Bundles may advertise a
// different address to remote agents, but the certificate identity stays the same.
func importEnrollment(root string, args []string, input io.Reader) error {
	flags := flag.NewFlagSet("configure", flag.ContinueOnError)
	host := flags.String("host-ip", "", "NAS address for host monitoring")
	snapshot := flags.String("snapshot", "", "absolute path to the collector's inventory snapshot")
	if err := flags.Parse(args); err != nil {
		return err
	}
	ip, err := netip.ParseAddr(*host)
	if err != nil || !ip.IsGlobalUnicast() || flags.NArg() != 0 ||
		(*snapshot != "" && (!filepath.IsAbs(*snapshot) || strings.ContainsAny(*snapshot, "\r\n"))) {
		return errConfigArgs
	}

	dir := filepath.Join(root, "config")
	if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
		return errConfigExists
	}
	bundle, err := edgeonboarding.ReadAgentBundle(input)
	if err != nil {
		return fmt.Errorf("read enrollment: %w", err)
	}
	config, err := localConfig(bundle, dir, ip)
	if err != nil {
		return err
	}
	staging, err := os.MkdirTemp(root, ".configure-")
	if err != nil {
		return fmt.Errorf("create private config: %w", err)
	}
	defer func() { _ = os.RemoveAll(staging) }()
	for _, name := range []string{"certs", "checkers", "edge-records"} {
		if err := os.Mkdir(filepath.Join(staging, name), 0o700); err != nil {
			return fmt.Errorf("create enrollment directory: %w", err)
		}
	}
	files := map[string][]byte{
		"agent.json":              config,
		"certs/component.pem":     bundle.ComponentCert,
		"certs/component-key.pem": bundle.ComponentKey,
		"certs/ca-chain.pem":      bundle.CAChain,
	}
	if *snapshot != "" {
		files["checkers/workload-identity-snapshot.path"] = []byte(*snapshot)
	}
	for name, data := range files {
		if err := os.WriteFile(filepath.Join(staging, name), data, 0o600); err != nil {
			return fmt.Errorf("write enrollment asset: %w", err)
		}
	}
	if err := os.Rename(staging, dir); err != nil {
		return fmt.Errorf("publish enrollment: %w", err)
	}
	return nil
}

func localConfig(bundle *edgeonboarding.AgentBundle, dir string, host netip.Addr) ([]byte, error) {
	var cfg map[string]any
	if err := json.Unmarshal(bundle.ConfigJSON, &cfg); err != nil {
		return nil, errBadEnrollment
	}
	id, _ := cfg["agent_id"].(string)
	security, _ := cfg["gateway_security"].(map[string]any)
	if cfg["component_type"] != "agent" || strings.TrimSpace(id) == "" || security["mode"] != "mtls" {
		return nil, errBadEnrollment
	}
	if _, err := tls.X509KeyPair(bundle.ComponentCert, bundle.ComponentKey); err != nil ||
		!x509.NewCertPool().AppendCertsFromPEM(bundle.CAChain) {
		return nil, errBadEnrollment
	}
	delete(cfg, "nats_url")
	delete(cfg, "nats_creds_file")
	cfg["host_ip"] = host.String()
	cfg["gateway_addr"] = "127.0.0.1:50052"
	cfg["gateway_security"] = map[string]any{
		"mode": "mtls", "role": "agent", "server_name": "agent-gateway.serviceradar", "cert_dir": filepath.Join(dir, "certs"),
		"tls": map[string]string{"ca_file": "ca-chain.pem", "client_ca_file": "ca-chain.pem", "cert_file": "component.pem", "key_file": "component-key.pem"},
	}
	cfg["checkers_dir"] = filepath.Join(dir, "checkers")
	cfg["edge_record_sender"] = map[string]string{"spool_dir": filepath.Join(dir, "edge-records")}
	cfg["logging"] = map[string]string{"level": "info", "output": "stdout"}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("serialize agent configuration: %w", err)
	}
	return data, nil
}
