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
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/google/chasm/go/chasm"
	"github.com/google/chasm/go/chasm/chasmtest"
)

func testEnvelopeKey() ([]byte, string) {
	key := bytes.Repeat([]byte{0x42}, 32)
	return key, base64.StdEncoding.EncodeToString(key)
}

func testConfigWithKey(t *testing.T) (ncmConfig, []byte) {
	t.Helper()
	key, keyB64 := testEnvelopeKey()
	cfg := defaultConfig()
	cfg.EnvelopeKeyB64 = keyB64
	cfg.StateDir = t.TempDir()
	return cfg, key
}

func mustSeal(t *testing.T, key []byte, returnID string, bundle secretBundle) *sealedSecretsEnvelope {
	t.Helper()
	env, err := sealSecrets(key, returnID, bundle)
	if err != nil {
		t.Fatalf("sealSecrets: %v", err)
	}
	return env
}

func newFakeDevice(t *testing.T, banner string, handler func(cmd string, out io.Writer)) sessionConn {
	t.Helper()
	devInR, addonOutW := io.Pipe()
	addonInR, devOutW := io.Pipe()

	go func() {
		defer devOutW.Close()
		if banner != "" {
			_, _ = io.WriteString(devOutW, banner)
		}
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

func TestBuiltinBackupExtractsExactVerbatimConfigAndRedactsCollectorCreds(t *testing.T) {
	const syntheticConfig = "hostname leaf01.example.net\n" +
		"enable secret 9 $9$syntheticSecretValue\n" +
		"snmp-server community synthetic-comm RO\n" +
		"interface Ethernet1/1\n description Uplink\n ip address 192.0.2.1 255.255.255.252\n"

	cfg, key := testConfigWithKey(t)
	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "Authorized Access Only\n", func(cmd string, out io.Writer) {
			switch strings.TrimSpace(cmd) {
			case "":
				_, _ = io.WriteString(out, "leaf01#\n")
			case "terminal length 0":
				_, _ = io.WriteString(out, "terminal length 0\nleaf01#\n")
			case "show running-config":
				_, _ = io.WriteString(out, "show running-config\n"+syntheticConfig+"leaf01#\n")
			}
		}), nil
	})
	exec.clock = nil

	req := commandRequest{
		ReturnID:     "ret-backup-1",
		Operation:    "backup",
		DeviceUID:    "sr:leaf-1",
		Host:         "192.0.2.10",
		ConfigKind:   "running",
		VendorSyntax: "arista_eos",
		SealedSecrets: mustSeal(t, key, "ret-backup-1", secretBundle{
			Username:        "netops-secret-user",
			Password:        "collector-login-secret",
			SecretVariables: map[string]string{"RuntimeToken": "runtime-secret-token"},
		}),
	}
	payload, err := json.Marshal(req)
	if err != nil {
		t.Fatalf("marshal request: %v", err)
	}

	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error {
		return nil
	})
	if res.Status != "succeeded" {
		t.Fatalf("expected succeeded, got %s (%s)", res.Status, res.Error)
	}
	if res.Body != syntheticConfig {
		t.Fatalf("backup body mismatch:\ngot:  %q\nwant: %q", res.Body, syntheticConfig)
	}
	if strings.Contains(res.TraceRedacted, "netops-secret-user") ||
		strings.Contains(res.TraceRedacted, "collector-login-secret") ||
		strings.Contains(res.TraceRedacted, "runtime-secret-token") {
		t.Fatalf("expected redacted trace to omit collector username/password/runtime secrets")
	}
}

func TestBackupRejectsCLIErrorOutput(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "", func(cmd string, out io.Writer) {
			switch strings.TrimSpace(cmd) {
			case "":
				_, _ = io.WriteString(out, "rtr01#\n")
			case "terminal length 0":
				_, _ = io.WriteString(out, "rtr01#\n")
			case "show running-config":
				_, _ = io.WriteString(out, "% Invalid input detected at '^' marker.\nrtr01#\n")
			}
		}), nil
	})
	req := commandRequest{
		ReturnID:     "ret-cli-err",
		Operation:    "backup",
		DeviceUID:    "sr:rtr-1",
		Host:         "192.0.2.11",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-cli-err", secretBundle{
			Username: "netops",
			Password: "pw",
		}),
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != "failed" {
		t.Fatalf("expected CLI error to fail backup, got status=%s body=%q", res.Status, res.Body)
	}
}

func TestDialErrorRedactsCollectorCredentials(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	exec := newExecutor(func(_ context.Context, _ commandRequest, creds resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return sessionConn{}, errors.New("ssh failed for " + creds.Username + ":" + creds.Password)
	})
	req := commandRequest{
		ReturnID:     "ret-err-redact",
		Operation:    "backup",
		DeviceUID:    "sr:rtr-1",
		Host:         "192.0.2.11",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-err-redact", secretBundle{
			Username: "secret-login-user",
			Password: "secret-login-pass",
		}),
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != "failed" {
		t.Fatalf("expected failed")
	}
	if strings.Contains(res.Error, "secret-login-user") || strings.Contains(res.Error, "secret-login-pass") {
		t.Fatalf("expected error to redact collector credentials, got %q", res.Error)
	}
}

func TestRejectsPlaintextSecretsTelnetAndUnknownVendorOrOperation(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	exec := newExecutor(nil)

	cases := []struct {
		name string
		req  commandRequest
		want string
	}{
		{
			name: "plaintext password rejected",
			req: commandRequest{
				ReturnID:     "r1",
				Operation:    "backup",
				DeviceUID:    "sr:1",
				VendorSyntax: "cisco_ios",
				Password:     "plain-secret",
			},
			want: "plaintext_secrets_rejected",
		},
		{
			name: "telnet transport rejected",
			req: commandRequest{
				ReturnID:      "r2",
				Operation:     "backup",
				DeviceUID:     "sr:1",
				Transport:     "telnet",
				VendorSyntax:  "cisco_ios",
				SealedSecrets: mustSeal(t, key, "r2", secretBundle{Username: "u", Password: "p"}),
			},
			want: "unsupported_transport",
		},
		{
			name: "unknown vendor rejected",
			req: commandRequest{
				ReturnID:      "r3",
				Operation:     "backup",
				DeviceUID:     "sr:1",
				VendorSyntax:  "nokia_srl",
				SealedSecrets: mustSeal(t, key, "r3", secretBundle{Username: "u", Password: "p"}),
			},
			want: "unsupported_vendor_syntax",
		},
		{
			name: "unknown operation rejected",
			req: commandRequest{
				ReturnID:      "r4",
				Operation:     "reboot",
				DeviceUID:     "sr:1",
				VendorSyntax:  "cisco_ios",
				SealedSecrets: mustSeal(t, key, "r4", secretBundle{Username: "u", Password: "p"}),
			},
			want: "unsupported_operation",
		},
		{
			name: "wrong return_id AAD fails decrypt",
			req: commandRequest{
				ReturnID:      "r5",
				Operation:     "backup",
				DeviceUID:     "sr:1",
				VendorSyntax:  "cisco_ios",
				SealedSecrets: mustSeal(t, key, "other-return", secretBundle{Username: "u", Password: "p"}),
			},
			want: "sealed_secrets_decrypt_failed",
		},
	}

	for _, tc := range cases {
		payload, _ := json.Marshal(tc.req)
		res := exec.runReturn(context.Background(), tc.req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
		if res.Status != "failed" || !strings.Contains(res.Error, tc.want) {
			t.Fatalf("%s: expected failed containing %q, got status=%s err=%q", tc.name, tc.want, res.Status, res.Error)
		}
	}
}

func TestCommandScriptCSequenceAndTraceBodyRedaction(t *testing.T) {
	cfg, key := testConfigWithKey(t)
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

	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "", func(cmd string, out io.Writer) {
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
				_, _ = io.WriteString(out, "Applied synth-bgp-md5\nrtr01(config-if)#\n")
			case "end":
				_, _ = io.WriteString(out, "rtr01#\n")
			}
		}), nil
	})

	req := commandRequest{
		ReturnID:     "ret-script-1",
		Operation:    "script",
		DeviceUID:    "sr:rtr-1",
		Host:         "198.51.100.1",
		VendorSyntax: "cisco_ios",
		FSMJSON:      fsm,
		SealedSecrets: mustSeal(t, key, "ret-script-1", secretBundle{
			Username:        "netops",
			Password:        "pw",
			SecretVariables: map[string]string{"BgpKey": "synth-bgp-md5"},
		}),
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error {
		return nil
	})
	if res.Status != "succeeded" {
		t.Fatalf("script failed: %s", res.Error)
	}
	if len(seen) != 4 || seen[1] != "interface GigabitEthernet0/1" || seen[3] != "end" {
		t.Fatalf("unexpected C_SEQUENCE command order: %v", seen)
	}
	if strings.Contains(res.TraceRedacted, "synth-bgp-md5") || strings.Contains(res.Body, "synth-bgp-md5") {
		t.Fatalf("expected secret runtime variable redacted from trace and output body")
	}
	_ = chasm.RedactionString
}

func TestLiteralRestorePreservesDollarHashesAndJunosBraceConfig(t *testing.T) {
	cfg, key := testConfigWithKey(t)

	// 1. IOS literal restore preserves $9$... without variable interpolation.
	iosBody := "hostname edge01.example.net\nenable secret 9 $9$syntheticSecretValue\n"
	var iosSent []string
	iosExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "", func(cmd string, out io.Writer) {
			trimmed := strings.TrimSpace(cmd)
			if trimmed != "" {
				iosSent = append(iosSent, trimmed)
			}
			switch trimmed {
			case "", "terminal length 0", "end":
				_, _ = io.WriteString(out, "edge01#\n")
			default:
				_, _ = io.WriteString(out, "edge01(config)#\n")
			}
		}), nil
	})

	var gz bytes.Buffer
	zw := gzip.NewWriter(&gz)
	_, _ = zw.Write([]byte(iosBody))
	_ = zw.Close()
	sum := sha256.Sum256([]byte(iosBody))

	req := commandRequest{
		ReturnID:           "ret-restore-ios",
		Operation:          "rollback",
		DeviceUID:          "sr:edge-1",
		Host:               "192.0.2.20",
		VendorSyntax:       "cisco_ios",
		RestoreBodyGzipB64: base64.StdEncoding.EncodeToString(gz.Bytes()),
		RestoreBodySHA256:  hex.EncodeToString(sum[:]),
		SealedSecrets:      mustSeal(t, key, "ret-restore-ios", secretBundle{Username: "u", Password: "p"}),
	}
	payload, _ := json.Marshal(req)
	res := iosExec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != "succeeded" {
		t.Fatalf("ios literal restore failed: %s", res.Error)
	}
	foundSecret := false
	for _, line := range iosSent {
		if line == "enable secret 9 $9$syntheticSecretValue" {
			foundSecret = true
		}
	}
	if !foundSecret {
		t.Fatalf("expected literal $9$ secret line, sent: %v", iosSent)
	}

	// 2. Junos brace restore uses `load override terminal` + EOF + `commit and-quit`.
	junosBody := "system {\n    host-name cr01.example.net;\n}\n"
	var junosRaw bytes.Buffer
	junosExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer devOutW.Close()
			buf := make([]byte, 4096)
			for {
				n, err := devInR.Read(buf)
				if n > 0 {
					chunk := string(buf[:n])
					junosRaw.WriteString(chunk)
					switch {
					case strings.Contains(chunk, "commit and-quit"):
						_, _ = io.WriteString(devOutW, "cr01>\n")
					case strings.Contains(chunk, "configure"), strings.Contains(chunk, "\x04"):
						_, _ = io.WriteString(devOutW, "cr01#\n")
					case strings.Contains(chunk, "set cli screen-length 0"), chunk == "\n":
						_, _ = io.WriteString(devOutW, "cr01>\n")
					}
				}
				if err != nil {
					return
				}
			}
		}()
		return sessionConn{ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW}}, nil
	})

	gz.Reset()
	zw = gzip.NewWriter(&gz)
	_, _ = zw.Write([]byte(junosBody))
	_ = zw.Close()
	sum = sha256.Sum256([]byte(junosBody))

	jReq := commandRequest{
		ReturnID:           "ret-restore-junos",
		Operation:          "rollback",
		DeviceUID:          "sr:cr-1",
		Host:               "192.0.2.21",
		VendorSyntax:       "juniper_junos",
		RestoreBodyGzipB64: base64.StdEncoding.EncodeToString(gz.Bytes()),
		RestoreBodySHA256:  hex.EncodeToString(sum[:]),
		SealedSecrets:      mustSeal(t, key, "ret-restore-junos", secretBundle{Username: "u", Password: "p"}),
	}
	jPayload, _ := json.Marshal(jReq)
	jRes := junosExec.runReturn(context.Background(), jReq.ReturnID, jPayload, cfg, func(_, _, _, _ string) error { return nil })
	if jRes.Status != "succeeded" {
		t.Fatalf("junos brace restore failed: %s", jRes.Error)
	}
	sentText := junosRaw.String()
	if !strings.Contains(sentText, "load override terminal\n") || !strings.Contains(sentText, junosBody) || !strings.Contains(sentText, "commit and-quit\n") {
		t.Fatalf("expected Junos load override terminal + verbatim brace body, got: %q", sentText)
	}
}

func TestDurableAdmissionDeduplicatesRedeliveryAndRecoversInterruptedAttempt(t *testing.T) {
	stateDir := t.TempDir()
	key, keyB64 := testEnvelopeKey()
	var runs atomic.Int32

	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		runs.Add(1)
		return newFakeDevice(t, "", func(cmd string, out io.Writer) {
			switch strings.TrimSpace(cmd) {
			case "", "terminal length 0":
				_, _ = io.WriteString(out, "sw01#\n")
			case "show running-config":
				_, _ = io.WriteString(out, "hostname sw01\nsw01#\n")
			}
		}), nil
	})

	a := newNCMAddonWithStateDir(exec, stateDir)
	cfgBytes, _ := json.Marshal(map[string]any{"envelope_key_b64": keyB64, "state_dir": stateDir})
	_, _ = a.Configure(context.Background(), cfgBytes)

	req := commandRequest{
		ReturnID:      "ret-dedup-1",
		Operation:     "backup",
		DeviceUID:     "sr:sw-1",
		Host:          "192.0.2.30",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-dedup-1", secretBundle{Username: "u", Password: "p"}),
	}
	payload, _ := json.Marshal(req)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	frames := make(chan *addon.RecordReturnFrame, 2)
	acks, err := a.StreamRecordReturns(ctx, frames)
	if err != nil {
		t.Fatalf("StreamRecordReturns: %v", err)
	}

	frames <- &addon.RecordReturnFrame{ReturnId: "ret-dedup-1", Payload: payload}
	if ack := <-acks; ack != "ret-dedup-1" {
		t.Fatalf("unexpected ack %q", ack)
	}
	// Duplicate redelivery must ack without re-executing.
	frames <- &addon.RecordReturnFrame{ReturnId: "ret-dedup-1", Payload: payload}
	if ack := <-acks; ack != "ret-dedup-1" {
		t.Fatalf("unexpected duplicate ack %q", ack)
	}

	a.wg.Wait()
	if got := runs.Load(); got != 1 {
		t.Fatalf("expected exactly 1 execution across duplicate deliveries, got %d", got)
	}

	// Simulate an interrupted admitted return on restart: journal marks it ambiguous failed.
	jDir := t.TempDir()
	j1, _, err := openExecutionJournal(jDir)
	if err != nil {
		t.Fatalf("openExecutionJournal: %v", err)
	}
	dup, err := j1.admit(commandRequest{
		ReturnID:     "ret-crashed",
		Operation:    "script",
		DeviceUID:    "sr:sw-2",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
	})
	if err != nil || dup {
		t.Fatalf("admit failed: dup=%v err=%v", dup, err)
	}
	j2, recovered, err := openExecutionJournal(jDir)
	if err != nil {
		t.Fatalf("reopen journal: %v", err)
	}
	if len(recovered) != 1 || recovered[0].ReturnID != "ret-crashed" || recovered[0].Status != "failed" {
		t.Fatalf("expected interrupted return recovered as failed, got %+v", recovered)
	}
	dupAfter, _ := j2.admit(commandRequest{ReturnID: "ret-crashed"})
	if !dupAfter {
		t.Fatalf("expected crashed return_id to remain deduplicated after restart")
	}
}

func TestSpoolChunksStayWithinRelayLimitAndReassembleExactSHA256(t *testing.T) {
	large := strings.Repeat("interface Ethernet1/1\n description synthetic-port\n!\n", 4500)
	var relayedID string
	s := newSpool(1, func(rid string) { relayedID = rid })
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
		if chunk.ChunkIndex != idx || chunk.TotalChunks != len(frames) || chunk.TotalBytes != len(large) {
			t.Fatalf("bad chunk metadata %+v", chunk)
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

	s.ack(frames[len(frames)-1].GetSeq())
	if relayedID != "ret-large-1" {
		t.Fatalf("expected onRelayed callback for ret-large-1, got %q", relayedID)
	}
}

func TestHostKeyPolicyRejectsMismatch(t *testing.T) {
	a := newNCMAddonWithStateDir(nil, t.TempDir())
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
	if len(vendorProfiles) != 7 {
		t.Fatalf("expected exactly 7 canonical vendor profiles, got %d", len(vendorProfiles))
	}
	for vendor := range vendorProfiles {
		req := commandRequest{
			Operation:    "backup",
			VendorSyntax: vendor,
			ConfigKind:   "running",
		}
		if _, err := buildMachine(req, resolvedSecrets{}, chasmtest.NewFakeClock(time.Unix(0, 0))); err != nil {
			t.Fatalf("built-in FSM for %s failed to compile: %v", vendor, err)
		}
	}
}
