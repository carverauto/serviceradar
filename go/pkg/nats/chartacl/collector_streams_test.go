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

package chartacl

import (
	"bytes"
	"crypto/x509"
	"encoding/json"
	"errors"
	"net"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/nats-io/nats.go/jetstream"
)

func TestCollectorStreamsOverHybridTLS(t *testing.T) {
	const loopbackEphemeralAddr = "127.0.0.1:0"

	for _, service := range []struct {
		name, binaryEnv, stream string
	}{
		{"flow-collector", flowCollectorBinaryEnv, "flows"},
		{"trapd", trapdBinaryEnv, "SNMP_TRAPS"},
		{"bmp-collector", bmpCollectorBinaryEnv, "ARANCINI_CAUSAL"},
	} {
		t.Run(service.name, func(t *testing.T) {
			pki := newTestPKI(t)
			chart := renderChartWith(t, pki,
				map[string]any{"requireHybridClientKex": true},
				map[string]any{"flowCollector": map[string]any{"enabled": true}},
			)
			srv := startServer(t, chart.conf)
			core := jetStreamAs(t, pki, srv, coreSubject)
			if _, err := core.Stream(t.Context(), service.stream); !errors.Is(err, jetstream.ErrStreamNotFound) {
				t.Fatalf("expected %s to be absent before starting the collector, got %v", service.stream, err)
			}

			dir := t.TempDir()
			dn := "CN=serviceradar-" + service.name + ",OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
			cert, key := pki.issue(t, clientSubject(t, dn), x509.ExtKeyUsageClientAuth)
			certFile := filepath.Join(dir, "client.pem")
			keyFile := filepath.Join(dir, "client-key.pem")
			writeFile(t, certFile, pemBlock("CERTIFICATE", cert.Certificate[0]), 0o644)
			writeFile(t, keyFile, key, 0o600)

			tls := map[string]any{
				"ca_file":   filepath.Join(pki.dir, "root.pem"),
				"cert_file": certFile,
				"key_file":  keyFile,
			}
			config := map[string]any{
				"nats_url":    "tls://" + srv.Addr().String(),
				"stream_name": service.stream,
			}
			configFile := filepath.Join(dir, "collector.json")
			args := []string{"--config", configFile}
			var trapAddr *net.UDPAddr
			switch service.name {
			case "flow-collector":
				config["security"] = map[string]any{"mode": "mtls", "tls": tls}
				config["stream_max_bytes"] = 1 << 20
				config["listeners"] = []map[string]string{
					{"protocol": "sflow", "listen_addr": loopbackEphemeralAddr, "subject": "flows.raw.sflow"},
				}
				args = append(args, "--bootstrap-stream")
			case "trapd":
				tls["mode"] = "mtls"
				config["nats_security"] = tls
				delete(config, "stream_name")
				trapAddr = freeUDPAddr(t)
				config["listen_addr"] = trapAddr.String()
				config["state_dir"] = dir
				// The deployment control plane creates this work queue. The collector
				// only needs permission to publish a compressed batch to its block.
				if _, err := core.CreateStream(t.Context(), jetstream.StreamConfig{
					Name:      service.stream,
					Subjects:  []string{"traps.snmp.v1.>"},
					Retention: jetstream.WorkQueuePolicy,
					Discard:   jetstream.DiscardNew,
					MaxBytes:  1 << 20,
				}); err != nil {
					t.Fatal(err)
				}
			case "bmp-collector":
				config["listen_addr"] = loopbackEphemeralAddr
				config["metrics_addr"] = loopbackEphemeralAddr
				config["stream_max_bytes"] = 1 << 20
				config["nats_tls_ca_cert_path"] = tls["ca_file"]
				config["nats_tls_client_cert_path"] = certFile
				config["nats_tls_client_key_path"] = keyFile
			}
			data, err := json.Marshal(config)
			if err != nil {
				t.Fatal(err)
			}
			writeFile(t, configFile, data, 0o600)

			process := startCollectorBinary(t, service.binaryEnv, dir, args...)
			stream := waitForStream(t, core, service.stream, process)
			if trapAddr != nil {
				verifyTrapBatch(t, trapAddr, stream, process)
				if _, err := core.Stream(t.Context(), "events"); !errors.Is(err, jetstream.ErrStreamNotFound) {
					t.Fatalf("trap delivery must not require an events stream, got %v", err)
				}
			}
		})
	}
}

// The receiver listens on UDP and sends the binary batch under chart-issued credentials.
func verifyTrapBatch(t *testing.T, addr *net.UDPAddr, stream jetstream.Stream, process *collectorProcess) {
	t.Helper()
	conn, err := net.DialUDP("udp", nil, addr)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	// Synthetic SNMPv2c notification with an empty varbind list.
	packet := []byte{0x30, 0x19, 0x02, 1, 1, 0x04, 7, 'e', 'x', 'a', 'm', 'p', 'l', 'e',
		0xa7, 11, 0x02, 1, 1, 0x02, 1, 0, 0x02, 1, 0, 0x30, 0}
	stop := time.Now().Add(30 * time.Second)
	for time.Now().Before(stop) {
		_, _ = conn.Write(packet)
		time.Sleep(100 * time.Millisecond)
		msg, err := stream.GetMsg(t.Context(), 1)
		if errors.Is(err, jetstream.ErrMsgNotFound) {
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		if !strings.HasPrefix(msg.Subject, "traps.snmp.v1.default.b") ||
			!bytes.HasPrefix(msg.Data, []byte{0x28, 0xb5, 0x2f, 0xfd}) ||
			msg.Header.Get("Sr-Log-Schema") != "otlp-normalized-v1" || msg.Header.Get("Nats-Msg-Id") == "" {
			t.Fatalf("expected a schema-tagged zstd OTLP trap with a stable ID on a block subject, got %q (%d bytes)", msg.Subject, len(msg.Data))
		}
		return
	}
	t.Fatalf("no stored trap from the receiver: %s", process.output())
}
