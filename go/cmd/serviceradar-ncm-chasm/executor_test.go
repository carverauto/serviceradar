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
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/google/chasm/go/chasm"
	"github.com/google/chasm/go/chasm/chasmtest"
)

type fakeDeviceConn struct {
	r *io.PipeReader
	w *io.PipeWriter
}

func newFakeDevice(t *testing.T, handler func(cmd string, out io.Writer)) sessionConn {
	t.Helper()
	devInR, addonOutW := io.Pipe()
	addonInR, devOutW := io.Pipe()

	go func() {
		defer devOutW.Close()
		scanner := bufio.NewScanner(devInR)
		for scanner.Scan() {
			handler(scanner.Text(), devOutW)
		}
	}()

	return sessionConn{
		ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW},
		hostKeySHA256:   "SHA256:syntheticHostKeyFingerprintForTests000",
	}
}

type pipeRWC struct {
	r *io.PipeReader
	w *io.PipeWriter
}

func (p *pipeRWC) Read(b []byte) (int, error)  { return p.r.Read(b) }
func (p *pipeRWC) Write(b []byte) (int, error) { return p.w.Write(b) }
func (p *pipeRWC) Close() error {
	_ = p.w.Close()
	return p.r.Close()
}

func TestBuiltinBackupPreservesVerbatimBodyAndRedactsSecretsInTrace(t *testing.T) {
	const syntheticConfig = "hostname leaf01.example.net\n" +
		"enable secret 9 $9$syntheticSecretValue\n" +
		"snmp-server community synthetic-comm RO\n" +
		"interface Ethernet1/1\n description Uplink\n ip address 192.0.2.1 255.255.255.252\n"

	exec := newExecutor(func(_ context.Context, _ commandRequest, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, func(cmd string, out io.Writer) {
			switch strings.TrimSpace(cmd) {
			case "":
				_, _ = io.WriteString(out, "leaf01#\n")
			case "terminal length 0":
				_, _ = io.WriteString(out, "leaf01#\n")
			case "show running-config":
				_, _ = io.WriteString(out, syntheticConfig+"leaf01#\n")
			}
		}), nil
	})
	exec.clock = nil

	req := commandRequest{
		ReturnID:        "ret-backup-1",
		Operation:       "backup",
		DeviceUID:       "sr:leaf-1",
		Host:            "192.0.2.10",
		ConfigKind:      "running",
		VendorSyntax:    "arista_eos",
		Username:        "netops",
		Password:        "collector-login-secret",
		SecretVariables: map[string]string{"RuntimeToken": "runtime-secret-token"},
	}
	payload, err := json.Marshal(req)
	if err != nil {
		t.Fatalf("marshal request: %v", err)
	}

	res := exec.runReturn(context.Background(), req.ReturnID, payload, defaultConfig(), func(_, _, _, _ string) error {
		return nil
	})
	if res.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %s (%s)", res.Status, res.Error)
	}
	// Verbatim backup retains config secrets for rollback fidelity.
	if !strings.Contains(res.Body, "$9$syntheticSecretValue") {
		t.Fatalf("expected verbatim backup body to retain enable secret, got: %q", res.Body)
	}
	if strings.Contains(res.TraceRedacted, "collector-login-secret") || strings.Contains(res.TraceRedacted, "runtime-secret-token") {
		t.Fatalf("expected redacted trace to omit collector/runtime secrets")
	}
}

func TestCommandScriptCSequenceAndTraceRedaction(t *testing.T) {
	var seen []string
	fsm := `{
		"name": "ios-command-script",
		"parameters": {"default_timeout_ms": 5000, "global_timeout_ms": 15000},
		"state": [
			{
				"name": "Start",
				"send_first": "\n",
				"mode": "C_SEQUENCE",
				"case": [
					{"regexp": "#\\s*$", "send": "configure terminal\n"},
					{"regexp": "\\(config\\)#\\s*$", "send": "interface GigabitEthernet0/1\n"},
					{"regexp": "\\(config-if\\)#\\s*$", "send": "description Uplink-{{{V.BgpKey.Value}}}\n"},
					{"regexp": "\\(config-if\\)#\\s*$", "send": "end\n"},
					{"regexp": "#\\s*$", "result": "R_SUCCESS", "result_message": "script applied", "goto": "End"}
				]
			}
		]
	}`

	exec := newExecutor(func(_ context.Context, _ commandRequest, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, func(cmd string, out io.Writer) {
			trimmed := strings.TrimSpace(cmd)
			if trimmed != "" {
				seen = append(seen, trimmed)
			}
			switch trimmed {
			case "":
				_, _ = io.WriteString(out, "rtr01#\n")
			case "configure terminal":
				_, _ = io.WriteString(out, "rtr01(config)#\n")
			case "interface GigabitEthernet0/1":
				_, _ = io.WriteString(out, "rtr01(config-if)#\n")
			case "description Uplink-synth-bgp-md5":
				_, _ = io.WriteString(out, "rtr01(config-if)#\n")
			case "end":
				_, _ = io.WriteString(out, "rtr01#\n")
			}
		}), nil
	})

	req := commandRequest{
		ReturnID:        "ret-script-1",
		Operation:       "script",
		DeviceUID:       "sr:rtr-1",
		Host:            "198.51.100.1",
		VendorSyntax:    "cisco_ios",
		SecretVariables: map[string]string{"BgpKey": "synth-bgp-md5"},
		FSMJSON:         fsm,
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, defaultConfig(), func(_, _, _, _ string) error {
		return nil
	})
	if res.Status != "succeeded" {
		t.Fatalf("script failed: %s", res.Error)
	}
	if len(seen) != 4 || seen[1] != "interface GigabitEthernet0/1" || seen[3] != "end" {
		t.Fatalf("unexpected C_SEQUENCE command order: %v", seen)
	}
	if strings.Contains(res.TraceRedacted, "synth-bgp-md5") {
		t.Fatalf("expected secret runtime variable redacted from trace, got %q", res.TraceRedacted)
	}
	_ = chasm.RedactionString
}

func TestSpoolChunksStayWithinRelayLimitAndReassembleExactSHA256(t *testing.T) {
	large := strings.Repeat("interface Ethernet1/1\n description synthetic-port\n!\n", 4500)
	s := newSpool(1)
	ok := s.enqueueChunked(executionResult{
		ReturnID:     "ret-large-1",
		Operation:    "backup",
		DeviceUID:    "sr:core-1",
		ConfigKind:   "running",
		VendorSyntax: "arista_eos",
		Status:       "succeeded",
		Body:         large,
	}, 64*1024)
	if !ok {
		t.Fatalf("enqueueChunked returned false")
	}

	frames, _ := s.after(0)
	if len(frames) < 3 {
		t.Fatalf("expected multiple chunks, got %d", len(frames))
	}

	var reassembled []byte
	var wantHash string
	for idx, frame := range frames {
		if len(frame.GetPayload()) > addon.MaxAddonRecordPayloadBytes {
			t.Fatalf("chunk %d exceeds 256 KiB: %d bytes", idx, len(frame.GetPayload()))
		}
		var chunk relayChunk
		if err := json.Unmarshal(frame.GetPayload(), &chunk); err != nil {
			t.Fatalf("unmarshal chunk %d: %v", idx, err)
		}
		if chunk.ChunkIndex != idx || chunk.TotalChunks != len(frames) {
			t.Fatalf("bad chunk ordering %d/%d", chunk.ChunkIndex, chunk.TotalChunks)
		}
		wantHash = chunk.TotalSHA256
		raw, err := base64.StdEncoding.DecodeString(chunk.DataB64)
		if err != nil {
			t.Fatalf("decode b64 chunk %d: %v", idx, err)
		}
		reassembled = append(reassembled, raw...)
	}

	sum := sha256.Sum256(reassembled)
	if got := hex.EncodeToString(sum[:]); got != wantHash || string(reassembled) != large {
		t.Fatalf("reassembled payload mismatch: got hash %s want %s", got, wantHash)
	}
}

func TestHostKeyPolicyRejectsMismatch(t *testing.T) {
	a := newNCMAddon(nil)
	if err := a.verifyOrPinHostKey(hostKeyPolicyKnownHosts, "192.0.2.27:22", "SHA256:expected", "SHA256:wrong"); err != errHostKeyMismatch {
		t.Fatalf("expected ssh_host_key_mismatch, got %v", err)
	}
	if err := a.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.28:22", "", "SHA256:first"); err != nil {
		t.Fatalf("expected TOFU first pin to succeed, got %v", err)
	}
	if err := a.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.28:22", "", "SHA256:changed"); err != errHostKeyMismatch {
		t.Fatalf("expected TOFU change to fail, got %v", err)
	}
}

func TestVendorFSMsAllCompileWithChasm(t *testing.T) {
	for vendor := range vendorProfiles {
		req := commandRequest{
			VendorSyntax: vendor,
			ConfigKind:   "running",
		}
		if _, err := buildMachine(req, chasmtest.NewFakeClock(time.Unix(0, 0))); err != nil {
			t.Fatalf("built-in FSM for %s failed to compile: %v", vendor, err)
		}
	}
}
