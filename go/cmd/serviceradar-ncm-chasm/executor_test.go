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
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/google/chasm/go/chasm"
	"github.com/google/chasm/go/chasm/chasmtest"
)

var (
	errSSHFailed                      = errors.New("ssh failed")
	errShouldNotDial                  = errors.New("should_not_dial")
	errShouldNotRun                   = errors.New("should_not_run")
	errDone                           = errors.New("done")
	errShouldNotDialOnUnsupportedKind = errors.New("should_not_dial_on_unsupported_kind")
)

const (
	testDisablePaging = "terminal length 0"
	testEndCommand    = "end"
	testShowRunning   = "show running-config"
	testSucceeded     = "succeeded"
	testFailed        = "failed"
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
	aeads, err := compileEnvelopeKeys([]string{keyB64})
	if err != nil {
		t.Fatalf("compileEnvelopeKeys: %v", err)
	}
	cfg.envelopeAEADs = aeads
	return cfg, key
}

func sealSecrets(key []byte, returnID string, bundle secretBundle) (*sealedSecretsEnvelope, error) {
	if len(key) != 32 {
		return nil, errInvalidEnvelopeKey
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	plaintext, err := json.Marshal(bundle)
	if err != nil {
		return nil, err
	}
	var aadStack [128]byte
	aad := appendEnvelopeAAD(aadStack[:0], returnID)
	sealed := gcm.Seal(nil, nonce, plaintext, aad)
	tagLen := gcm.Overhead()
	ct := sealed[:len(sealed)-tagLen]
	tag := sealed[len(sealed)-tagLen:]
	return &sealedSecretsEnvelope{
		Alg:           "A256GCM",
		NonceB64:      base64.StdEncoding.EncodeToString(nonce),
		CiphertextB64: base64.StdEncoding.EncodeToString(ct),
		TagB64:        base64.StdEncoding.EncodeToString(tag),
	}, nil
}

func enqueueChunkedForTest(s *spool, res executionResult, chunkSize int) error {
	payloads, err := s.prepareChunkPayloads(res, chunkSize)
	if err != nil {
		return err
	}
	_, err = s.enqueuePrepared(payloads, res.ReturnID, nil)
	return err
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
		defer func() { _ = devOutW.Close() }()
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
			case testDisablePaging:
				_, _ = io.WriteString(out, "terminal length 0\nleaf01#\n")
			case testShowRunning:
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
	if res.Status != testSucceeded {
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
			case testDisablePaging:
				_, _ = io.WriteString(out, "rtr01#\n")
			case testShowRunning:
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
	if res.Status != testFailed {
		t.Fatalf("expected CLI error to fail backup, got status=%s body=%q", res.Status, res.Body)
	}
}

func TestDialErrorRedactsCollectorCredentials(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	exec := newExecutor(func(_ context.Context, _ commandRequest, creds resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return sessionConn{}, fmt.Errorf("%w for %s:%s", errSSHFailed, creds.Username, creds.Password)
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
	if res.Status != testFailed {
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
			name: "unsupported transport rejected",
			req: commandRequest{
				ReturnID:      "r2",
				Operation:     "backup",
				DeviceUID:     "sr:1",
				Transport:     "netconf",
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
		if res.Status != testFailed || !strings.Contains(res.Error, tc.want) {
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
			case testEndCommand:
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
	if res.Status != testSucceeded {
		t.Fatalf("script failed: %s", res.Error)
	}
	if len(seen) != 4 || seen[1] != "interface GigabitEthernet0/1" || seen[3] != testEndCommand {
		t.Fatalf("unexpected C_SEQUENCE command order: %v", seen)
	}
	if strings.Contains(res.TraceRedacted, "synth-bgp-md5") || strings.Contains(res.Body, "synth-bgp-md5") {
		t.Fatalf("expected secret runtime variable redacted from trace and output body")
	}
	_ = chasm.RedactionString
}

func TestLiteralRestoreRejectsUnsafeMergeAndSupportsJunosOverride(t *testing.T) {
	cfg, key := testConfigWithKey(t)

	encodeBody := func(body string) (string, string) {
		var gz bytes.Buffer
		zw := gzip.NewWriter(&gz)
		_, _ = zw.Write([]byte(body))
		_ = zw.Close()
		sum := sha256.Sum256([]byte(body))
		return base64.StdEncoding.EncodeToString(gz.Bytes()), hex.EncodeToString(sum[:])
	}

	// 1. Vendors without safe inline full replacement must fail before dialing.
	var dialed atomic.Int32
	rejectExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		dialed.Add(1)
		return sessionConn{}, errShouldNotDial
	})
	iosB64, iosSHA := encodeBody("hostname edge01.example.net\nenable secret 9 $9$syntheticSecretValue\nend\n")
	for _, tc := range []struct {
		vendor string
		want   string
	}{
		{"cisco_ios", "restore_requires_staged_replace: cisco_ios"},
		{"cisco_nxos", "restore_requires_staged_replace: cisco_nxos"},
		{"cisco_iosxr", "restore_requires_staged_replace: cisco_iosxr"},
		{"arista_eos", "restore_requires_staged_replace: arista_eos"},
		{"vyos", "restore_requires_staged_replace: vyos"},
		{"mikrotik_routeros", "unsupported_restore_vendor: mikrotik_routeros"},
	} {
		req := commandRequest{
			ReturnID:           "ret-restore-" + tc.vendor,
			Operation:          "rollback",
			DeviceUID:          "sr:edge-1",
			Host:               "192.0.2.20",
			VendorSyntax:       tc.vendor,
			RestoreBodyGzipB64: iosB64,
			RestoreBodySHA256:  iosSHA,
			SealedSecrets:      mustSeal(t, key, "ret-restore-"+tc.vendor, secretBundle{Username: "synth-user", Password: "synth-pass"}),
		}
		payload, _ := json.Marshal(req)
		res := rejectExec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
		if res.Status != testFailed || res.Error != tc.want {
			t.Fatalf("%s: expected failed %q, got status=%s err=%q", tc.vendor, tc.want, res.Status, res.Error)
		}
	}

	// 2. Junos set-format restore merges instead of overriding, so reject before dialing.
	setB64, setSHA := encodeBody("set system host-name cr01.example.net\n")
	jSetReq := commandRequest{
		ReturnID:           "ret-restore-junos-set",
		Operation:          "rollback",
		DeviceUID:          "sr:cr-1",
		Host:               "192.0.2.21",
		VendorSyntax:       "juniper_junos",
		RestoreBodyGzipB64: setB64,
		RestoreBodySHA256:  setSHA,
		SealedSecrets:      mustSeal(t, key, "ret-restore-junos-set", secretBundle{Username: "synth-user", Password: "synth-pass"}),
	}
	jSetPayload, _ := json.Marshal(jSetReq)
	jSetRes := rejectExec.runReturn(context.Background(), jSetReq.ReturnID, jSetPayload, cfg, func(_, _, _, _ string) error { return nil })
	if jSetRes.Status != testFailed || jSetRes.Error != "unsupported_restore_format: juniper_junos:set" {
		t.Fatalf("junos set restore: expected failed unsupported_restore_format, got status=%s err=%q", jSetRes.Status, jSetRes.Error)
	}
	if dialed.Load() != 0 {
		t.Fatalf("expected rejected restores never to dial device, dialed=%d", dialed.Load())
	}

	// 3. Junos brace restore uses `load override terminal` + verbatim body + EOF + `commit and-quit`.
	junosBody := "system {\r\n    host-name cr01.example.net;\n}\r\n"
	var junosRaw bytes.Buffer
	junosExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer func() { _ = devOutW.Close() }()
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

	jB64, jSHA := encodeBody(junosBody)
	jReq := commandRequest{
		ReturnID:           "ret-restore-junos",
		Operation:          "rollback",
		DeviceUID:          "sr:cr-1",
		Host:               "192.0.2.21",
		VendorSyntax:       "juniper_junos",
		RestoreBodyGzipB64: jB64,
		RestoreBodySHA256:  jSHA,
		SealedSecrets:      mustSeal(t, key, "ret-restore-junos", secretBundle{Username: "u", Password: "p"}),
	}
	jPayload, _ := json.Marshal(jReq)
	jRes := junosExec.runReturn(context.Background(), jReq.ReturnID, jPayload, cfg, func(_, _, _, _ string) error { return nil })
	if jRes.Status != testSucceeded {
		t.Fatalf("junos brace restore failed: %s", jRes.Error)
	}
	sentText := junosRaw.String()
	if !strings.Contains(sentText, "load override terminal\n") ||
		!strings.Contains(sentText, junosBody) ||
		!strings.Contains(sentText, "\x04") ||
		!strings.Contains(sentText, "commit and-quit\n") {
		t.Fatalf("expected Junos load override terminal + verbatim brace body + EOF + commit and-quit, got: %q", sentText)
	}

	// 4. Junos restore Start state must use C_SEQUENCE.
	junosProfile := loadVendorCatalog()[vendorJunos]
	restoreMachine, err := buildJunosOverrideMachine(
		junosProfile,
		deriveSessionPrompts(vendorJunos, junosProfile, "cr01>"),
		mutationSessionPrompts(vendorJunos, junosProfile),
		junosBody,
		resolvedSecrets{},
		chasmtest.NewFakeClock(time.Unix(0, 0)),
		60,
	)
	if err != nil {
		t.Fatalf("buildJunosOverrideMachine: %v", err)
	}
	if len(restoreMachine.States) == 0 || restoreMachine.States[0].CaseMode != chasm.CaseModeSequence {
		t.Fatalf("expected Junos restore Start state to use CaseModeSequence, got %+v", restoreMachine.States[0].CaseMode)
	}

	assertJunosRestoreCLIErrors(t, cfg, jReq.ReturnID, jPayload)
}

func assertJunosRestoreCLIErrors(t *testing.T, cfg ncmConfig, returnID string, payload []byte) {
	t.Helper()

	var loadErrSent bytes.Buffer
	loadErrExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer func() { _ = devOutW.Close() }()
			buf := make([]byte, 4096)
			for {
				n, rerr := devInR.Read(buf)
				if n > 0 {
					chunk := string(buf[:n])
					loadErrSent.WriteString(chunk)
					switch {
					case strings.Contains(chunk, "\x04"):
						_, _ = io.WriteString(devOutW, "error: syntax error\ncr01#\n")
					case strings.Contains(chunk, "configure"):
						_, _ = io.WriteString(devOutW, "cr01#\n")
					case strings.Contains(chunk, "set cli screen-length 0"), chunk == "\n":
						_, _ = io.WriteString(devOutW, "cr01>\n")
					}
				}
				if rerr != nil {
					return
				}
			}
		}()
		return sessionConn{ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW}}, nil
	})
	loadErrRes := loadErrExec.runReturn(context.Background(), returnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if loadErrRes.Status != testFailed {
		t.Fatalf("expected load override CLI error to fail restore, got status=%s", loadErrRes.Status)
	}
	if strings.Contains(loadErrSent.String(), "commit and-quit") {
		t.Fatalf("expected load override CLI error to abort before sending commit and-quit, sent: %q", loadErrSent.String())
	}

	commitErrExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer func() { _ = devOutW.Close() }()
			buf := make([]byte, 4096)
			for {
				n, rerr := devInR.Read(buf)
				if n > 0 {
					chunk := string(buf[:n])
					switch {
					case strings.Contains(chunk, "commit and-quit"):
						_, _ = io.WriteString(devOutW, "error: commit failed\ncr01#\n")
					case strings.Contains(chunk, "configure"), strings.Contains(chunk, "\x04"):
						_, _ = io.WriteString(devOutW, "cr01#\n")
					case strings.Contains(chunk, "set cli screen-length 0"), chunk == "\n":
						_, _ = io.WriteString(devOutW, "cr01>\n")
					}
				}
				if rerr != nil {
					return
				}
			}
		}()
		return sessionConn{ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW}}, nil
	})
	commitErrRes := commitErrExec.runReturn(context.Background(), returnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if commitErrRes.Status != testFailed {
		t.Fatalf("expected commit CLI error to fail restore, got status=%s", commitErrRes.Status)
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
			case "", testDisablePaging:
				_, _ = io.WriteString(out, "sw01#\n")
			case testShowRunning:
				_, _ = io.WriteString(out, "hostname sw01\nsw01#\n")
			}
		}), nil
	})

	a := newNCMAddonWithStateDir(exec, stateDir)
	cfgBytes, _ := json.Marshal(map[string]any{"envelope_key_b64": keyB64})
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
	if len(recovered) != 1 || recovered[0].ReturnID != "ret-crashed" || recovered[0].Status != testFailed {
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
	err := enqueueChunkedForTest(s, executionResult{
		ReturnID:     "ret-large-1",
		Operation:    "backup",
		DeviceUID:    "sr:core-1",
		ConfigKind:   "running",
		VendorSyntax: "arista_eos",
		Status:       testSucceeded,
		Body:         large,
	}, 64*1024)
	if err != nil {
		t.Fatalf("enqueueChunkedForTest failed: %v", err)
	}

	frames, _ := s.after(0)
	if len(frames) < 3 {
		t.Fatalf("expected multiple chunks, got %d", len(frames))
	}

	reassembled := make([]byte, 0, len(large))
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
	if err := a.verifyOrPinHostKey(hostKeyPolicyKnownHosts, "192.0.2.27:22", "SHA256:expected", "SHA256:wrong"); !errors.Is(err, errHostKeyMismatch) {
		t.Fatalf("expected ssh_host_key_mismatch, got %v", err)
	}
	if err := a.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.28:22", "", "SHA256:first"); err != nil {
		t.Fatalf("expected TOFU first pin to succeed, got %v", err)
	}
	if err := a.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.28:22", "", "SHA256:changed"); !errors.Is(err, errHostKeyMismatch) {
		t.Fatalf("expected TOFU change to fail, got %v", err)
	}
}

func TestVendorFSMsAllCompileWithChasm(t *testing.T) {
	profiles := loadVendorCatalog()
	if len(profiles) != 7 {
		t.Fatalf("expected exactly 7 canonical vendor profiles, got %d", len(profiles))
	}
	for vendor, profile := range profiles {
		req := commandRequest{
			Operation:    "backup",
			VendorSyntax: vendor,
			ConfigKind:   "running",
		}
		if _, _, err := buildBuiltinMachine(req, profile, deriveSessionPrompts(vendor, profile, ""), resolvedSecrets{}, chasmtest.NewFakeClock(time.Unix(0, 0)), 60); err != nil {
			t.Fatalf("built-in FSM for %s failed to compile: %v", vendor, err)
		}
	}
}

func TestBackupPreservesMixedLineEndingsVerbatim(t *testing.T) {
	const mixedConfig = "hostname leaf01.example.net\r\n" +
		"interface Ethernet1/1\n" +
		" description synthetic-crlf\r\n" +
		"\r\n" +
		" ip address 192.0.2.1 255.255.255.252\n" +
		"end\r\n"

	cfg, key := testConfigWithKey(t)
	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "Banner\r\n", func(cmd string, out io.Writer) {
			switch strings.TrimSpace(cmd) {
			case "":
				_, _ = io.WriteString(out, "leaf01#\r\n")
			case testDisablePaging:
				_, _ = io.WriteString(out, "terminal length 0\r\nleaf01#\r\n")
			case testShowRunning:
				_, _ = io.WriteString(out, "show running-config\r\n"+mixedConfig+"leaf01#\r\n")
			}
		}), nil
	})

	req := commandRequest{
		ReturnID:      "ret-mixed-eol",
		Operation:     "backup",
		DeviceUID:     "sr:leaf-eol",
		Host:          "192.0.2.12",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-mixed-eol", secretBundle{Username: "u", Password: "p"}),
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != testSucceeded {
		t.Fatalf("expected succeeded, got %s (%s)", res.Status, res.Error)
	}
	if res.Body != mixedConfig {
		t.Fatalf("mixed line endings altered:\ngot:  %q\nwant: %q", res.Body, mixedConfig)
	}
}

func TestJournalFailsClosedAndBlocksAckOnPersistFailure(t *testing.T) {
	// 1. Corrupt, truncated, and missing-entries journals must fail closed.
	for _, tc := range []struct {
		name    string
		content string
	}{
		{"malformed_json", "{not-json"},
		{"empty_file", ""},
		{"missing_entries", `{"other":1}`},
		{"null_entry", `{"entries":{"r1":null}}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			if err := os.WriteFile(filepath.Join(dir, "returns-journal.json"), []byte(tc.content), 0o600); err != nil {
				t.Fatalf("write corrupt journal: %v", err)
			}
			var runs atomic.Int32
			exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
				runs.Add(1)
				return sessionConn{}, errShouldNotRun
			})
			a := newNCMAddonWithStateDir(exec, dir)
			h, err := a.Health(context.Background())
			if err != nil || h.Status != addon.HealthUnhealthy {
				t.Fatalf("expected unhealthy on %s, got %+v err=%v", tc.name, h, err)
			}
			cfgBytes, _ := json.Marshal(map[string]any{})
			cr, err := a.Configure(context.Background(), cfgBytes)
			if err != nil || cr.Accepted {
				t.Fatalf("expected Configure rejected on %s, got %+v err=%v", tc.name, cr, err)
			}

			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			frames := make(chan *addon.RecordReturnFrame, 1)
			acks, err := a.StreamRecordReturns(ctx, frames)
			if err != nil {
				t.Fatalf("StreamRecordReturns: %v", err)
			}
			frames <- &addon.RecordReturnFrame{ReturnId: "ret-corrupt", Payload: []byte(`{"operation":"backup"}`)}
			select {
			case ack := <-acks:
				t.Fatalf("expected no ack when journal corrupt, got %q", ack)
			case <-time.After(100 * time.Millisecond):
			}
			if runs.Load() != 0 {
				t.Fatalf("expected no execution when journal corrupt")
			}
		})
	}

	// 2. Admission persistence failure must block both execution and ack.
	t.Run("admit_persist_failure", func(t *testing.T) {
		dir := t.TempDir()
		var runs atomic.Int32
		exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
			runs.Add(1)
			return sessionConn{}, errShouldNotRun
		})
		a := newNCMAddonWithStateDir(exec, dir)
		h, _ := a.Health(context.Background())
		if h.Status != addon.HealthHealthy {
			t.Fatalf("expected healthy initial journal, got %+v", h)
		}
		// Place a directory at returns-journal.json.tmp so atomic write fails even as root.
		if err := os.Mkdir(filepath.Join(dir, "returns-journal.json.tmp"), 0o700); err != nil {
			t.Fatalf("mkdir blocker: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		frames := make(chan *addon.RecordReturnFrame, 1)
		acks, err := a.StreamRecordReturns(ctx, frames)
		if err != nil {
			t.Fatalf("StreamRecordReturns: %v", err)
		}
		frames <- &addon.RecordReturnFrame{ReturnId: "ret-unpersisted", Payload: []byte(`{"operation":"backup"}`)}
		select {
		case ack := <-acks:
			t.Fatalf("expected no ack when admission persist fails, got %q", ack)
		case <-time.After(100 * time.Millisecond):
		}
		if runs.Load() != 0 {
			t.Fatalf("expected no execution when admission persist fails")
		}
	})

	// 3. Unreadable state_dir (file instead of dir) rejects Configure without crashing.
	t.Run("unreadable_state_dir", func(t *testing.T) {
		blocker := filepath.Join(t.TempDir(), "not-a-dir")
		if err := os.WriteFile(blocker, []byte("x"), 0o600); err != nil {
			t.Fatalf("write blocker: %v", err)
		}
		a := newNCMAddonWithStateDir(nil, blocker)
		h, _ := a.Health(context.Background())
		if h.Status != addon.HealthUnhealthy {
			t.Fatalf("expected unhealthy for non-dir state_dir, got %+v", h)
		}
	})
}

func TestSpoolJSONEscapeBudgetAndTerminalFailureForOversizedResults(t *testing.T) {
	// 1. Heavily JSON-escaped metadata shrinks chunk 0 raw bytes instead of failing.
	body := strings.Repeat("A", 200*1024)
	escapedErr := strings.Repeat("\x00", 20*1024) // expands to ~120 KiB in JSON
	s := newSpool(1, nil)
	err := enqueueChunkedForTest(s, executionResult{
		ReturnID:     "ret-escaped-1",
		Operation:    "backup",
		DeviceUID:    "sr:esc-1",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		Status:       testSucceeded,
		Error:        escapedErr,
		Body:         body,
	}, maxRawChunkBytes)
	if err != nil {
		t.Fatalf("expected escaped metadata chunking to succeed, got %v", err)
	}
	frames, _ := s.after(0)
	if len(frames) < 2 {
		t.Fatalf("expected >= 2 chunks after shrinking chunk 0, got %d", len(frames))
	}
	reassembled := make([]byte, 0, len(body))
	for idx, frame := range frames {
		if len(frame.GetPayload()) > addon.MaxAddonRecordPayloadBytes {
			t.Fatalf("chunk %d exceeded 256 KiB: %d", idx, len(frame.GetPayload()))
		}
		var chunk relayChunk
		if err := json.Unmarshal(frame.GetPayload(), &chunk); err != nil {
			t.Fatalf("unmarshal chunk %d: %v", idx, err)
		}
		part, err := base64.StdEncoding.DecodeString(chunk.DataB64)
		if err != nil {
			t.Fatalf("decode b64 chunk %d: %v", idx, err)
		}
		reassembled = append(reassembled, part...)
	}
	if string(reassembled) != body {
		t.Fatalf("reassembled body mismatch after shrink: got %d bytes want %d", len(reassembled), len(body))
	}

	// 2. Heavily JSON-escaped trace is bounded cleanly to maxTraceJSONBytes.
	hugeTrace := strings.Repeat("\x00", 40*1024) // ~240 KiB escaped
	sTrace := newSpool(1, nil)
	if err := enqueueChunkedForTest(sTrace, executionResult{
		ReturnID:      "ret-trace-esc",
		Operation:     "backup",
		DeviceUID:     "sr:esc-2",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		Status:        testSucceeded,
		Body:          "hostname r1\n",
		TraceRedacted: hugeTrace,
	}, defaultRawChunkBytes); err != nil {
		t.Fatalf("expected escaped trace to be trimmed safely, got %v", err)
	}
	tFrames, _ := sTrace.after(0)
	if len(tFrames) != 1 || len(tFrames[0].GetPayload()) > addon.MaxAddonRecordPayloadBytes {
		t.Fatalf("unexpected trace frame count/size: %d", len(tFrames))
	}

	// 3. Result requiring > spoolLimit (2048) chunks fails immediately with errResultTooLarge.
	sTooMany := newSpool(1, nil)
	tooManyErr := enqueueChunkedForTest(sTooMany, executionResult{
		ReturnID:     "ret-too-many",
		Operation:    "backup",
		DeviceUID:    "sr:big-1",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		Status:       testSucceeded,
		Body:         strings.Repeat("B", (spoolLimit+10)*100),
	}, 100)
	if !errors.Is(tooManyErr, errResultTooLarge) {
		t.Fatalf("expected errResultTooLarge for >2048 chunks, got %v", tooManyErr)
	}

	// 4. enqueueResultBlockingFor emits a bounded terminal failure record instead of looping forever.
	dir := t.TempDir()
	a := newNCMAddonWithStateDir(nil, dir)
	done := make(chan struct{})
	go func() {
		a.enqueueResultBlockingFor(a.journal, executionResult{
			ReturnID:     "ret-oversized-meta",
			Operation:    "backup",
			DeviceUID:    "sr:big-2",
			ConfigKind:   "running",
			VendorSyntax: "cisco_ios",
			Status:       testSucceeded,
			Error:        strings.Repeat("E", 300*1024),
			Body:         "hostname r1\n",
		}, defaultRawChunkBytes)
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(1 * time.Second):
		t.Fatal("enqueueResultBlocking did not terminate promptly on oversized result")
	}
	failFrames, _ := a.records.after(0)
	if len(failFrames) != 1 {
		t.Fatalf("expected 1 terminal failure frame, got %d", len(failFrames))
	}
	var failChunk relayChunk
	if err := json.Unmarshal(failFrames[0].GetPayload(), &failChunk); err != nil {
		t.Fatalf("unmarshal terminal failure frame: %v", err)
	}
	if failChunk.Status != testFailed || failChunk.Error != "result_too_large" || failChunk.DataB64 != "" {
		t.Fatalf("unexpected terminal failure chunk: %+v", failChunk)
	}
}

func TestSSHHandshakeCancellationClosesStalledConn(t *testing.T) {
	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer func() { _ = ln.Close() }()

	_, portStr, _ := net.SplitHostPort(ln.Addr().String())
	port, _ := strconv.Atoi(portStr)

	acceptedClosed := make(chan struct{}, 2)
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer func() { _ = conn.Close() }()
				buf := make([]byte, 64)
				for {
					if _, err := conn.Read(buf); err != nil {
						acceptedClosed <- struct{}{}
						return
					}
				}
			}(c)
		}
	}()

	req := commandRequest{Host: "127.0.0.1", Port: port, SSHHostKeyPolicy: hostKeyPolicySkipVerify}
	creds := resolvedSecrets{Username: "u", Password: "p"}
	noopVerify := func(_, _, _, _ string) error { return nil }

	// 1. Timeout deadline closes stalled SSH handshake promptly.
	ctxTimeout, cancelTimeout := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancelTimeout()
	start := time.Now()
	_, err = defaultDial(ctxTimeout, req, creds, noopVerify)
	if err == nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("timeout took too long: %v", elapsed)
	}
	select {
	case <-acceptedClosed:
	case <-time.After(time.Second):
		t.Fatal("stalled server conn was not closed after deadline")
	}

	// 2. Explicit context cancellation aborts stalled SSH handshake promptly.
	ctxCancel, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(50 * time.Millisecond)
		cancel()
	}()
	start = time.Now()
	_, err = defaultDial(ctxCancel, req, creds, noopVerify)
	if err == nil || !errors.Is(err, context.Canceled) {
		t.Fatalf("expected Canceled, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("cancel took too long: %v", elapsed)
	}
	select {
	case <-acceptedClosed:
	case <-time.After(time.Second):
		t.Fatal("stalled server conn was not closed after cancel")
	}
}

func TestConfigureLoweringConcurrencyLimitCountsActiveSessions(t *testing.T) {
	dir := t.TempDir()
	key, keyB64 := testEnvelopeKey()

	started := make(chan string, 3)
	release1 := make(chan struct{})
	release2 := make(chan struct{})
	release3 := make(chan struct{})
	releases := map[string]chan struct{}{
		"ret-c1": release1,
		"ret-c2": release2,
		"ret-c3": release3,
	}

	exec := newExecutor(func(_ context.Context, req commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		started <- req.ReturnID
		<-releases[req.ReturnID]
		return sessionConn{}, errDone
	})

	a := newNCMAddonWithStateDir(exec, dir)
	cfg2, _ := json.Marshal(map[string]any{
		"envelope_key_b64":        keyB64,
		"max_concurrent_sessions": 2,
	})
	if res, err := a.Configure(context.Background(), cfg2); err != nil || !res.Accepted {
		t.Fatalf("Configure(2) failed: %+v err=%v", res, err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	frames := make(chan *addon.RecordReturnFrame, 3)
	acks, err := a.StreamRecordReturns(ctx, frames)
	if err != nil {
		t.Fatalf("StreamRecordReturns: %v", err)
	}

	send := func(rid string) {
		req := commandRequest{
			ReturnID:      rid,
			Operation:     "backup",
			DeviceUID:     "sr:dev-" + rid,
			Host:          "192.0.2.40",
			ConfigKind:    "running",
			VendorSyntax:  "cisco_ios",
			SealedSecrets: mustSeal(t, key, rid, secretBundle{Username: "u", Password: "p"}),
		}
		payload, _ := json.Marshal(req)
		frames <- &addon.RecordReturnFrame{ReturnId: rid, Payload: payload}
		if ack := <-acks; ack != rid {
			t.Fatalf("unexpected ack %q want %q", ack, rid)
		}
	}

	send("ret-c1")
	send("ret-c2")
	<-started
	<-started

	// Lower concurrency limit to 1 while 2 sessions are already active.
	cfg1, _ := json.Marshal(map[string]any{
		"envelope_key_b64":        keyB64,
		"max_concurrent_sessions": 1,
	})
	if res, err := a.Configure(context.Background(), cfg1); err != nil || !res.Accepted {
		t.Fatalf("Configure(1) failed: %+v err=%v", res, err)
	}

	send("ret-c3")
	select {
	case id := <-started:
		t.Fatalf("ret-c3 started while 2 sessions were active (limit=1): %s", id)
	case <-time.After(120 * time.Millisecond):
	}

	// Releasing 1 session leaves 1 active (still >= limit 1), so ret-c3 must still wait.
	close(release1)
	select {
	case id := <-started:
		t.Fatalf("ret-c3 started while 1 session was still active (limit=1): %s", id)
	case <-time.After(120 * time.Millisecond):
	}

	// Releasing the 2nd session drops active to 0 (< limit 1), so ret-c3 proceeds.
	close(release2)
	select {
	case id := <-started:
		if id != "ret-c3" {
			t.Fatalf("expected ret-c3 to start, got %s", id)
		}
	case <-time.After(time.Second):
		t.Fatal("ret-c3 did not start after active sessions drained below limit")
	}
	close(release3)
	a.wg.Wait()
}

func TestStartupConfigKindRestrictedToSupportedVendors(t *testing.T) {
	cfg, key := testConfigWithKey(t)

	catalog := newExecutor(nil)
	for _, vendor := range []string{"cisco_ios", "cisco_nxos", "arista_eos"} {
		p, err := catalog.lookupVendorProfile(vendor)
		if err != nil {
			t.Fatalf("lookupVendorProfile(%s): %v", vendor, err)
		}
		m, _, err := buildBuiltinBackupMachine(vendor, p, "startup", p.PromptRegex, 60, false)
		if err != nil {
			t.Fatalf("expected %s startup machine to succeed, got %v", vendor, err)
		}
		if err := m.Build(); err != nil {
			t.Fatalf("expected %s startup machine Build() to succeed, got %v", vendor, err)
		}

		var sawStartup atomic.Bool
		exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
			return newFakeDevice(t, "", func(cmd string, out io.Writer) {
				switch strings.TrimSpace(cmd) {
				case "":
					_, _ = io.WriteString(out, "sw01#\n")
				case testDisablePaging:
					_, _ = io.WriteString(out, "terminal length 0\nsw01#\n")
				case "show startup-config":
					sawStartup.Store(true)
					_, _ = io.WriteString(out, "show startup-config\nhostname sw01\nsw01#\n")
				}
			}), nil
		})
		req := commandRequest{
			ReturnID:      "ret-startup-ok-" + vendor,
			Operation:     "backup",
			DeviceUID:     "sr:1",
			Host:          "192.0.2.50",
			ConfigKind:    "startup",
			VendorSyntax:  vendor,
			SealedSecrets: mustSeal(t, key, "ret-startup-ok-"+vendor, secretBundle{Username: "u", Password: "p"}),
		}
		payload, _ := json.Marshal(req)
		res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
		if res.Status != testSucceeded || !sawStartup.Load() {
			t.Fatalf("runReturn(%s, startup): expected succeeded via show startup-config, got status=%s err=%q sawStartup=%v",
				vendor, res.Status, res.Error, sawStartup.Load())
		}
	}

	noDialExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return sessionConn{}, errShouldNotDialOnUnsupportedKind
	})
	for _, vendor := range []string{"cisco_iosxr", "juniper_junos", "vyos", "mikrotik_routeros"} {
		want := "unsupported_config_kind_for_vendor: " + vendor + ":startup"
		p, err := catalog.lookupVendorProfile(vendor)
		if err != nil {
			t.Fatalf("lookupVendorProfile(%s): %v", vendor, err)
		}
		if _, _, err := buildBuiltinBackupMachine(vendor, p, "startup", p.PromptRegex, 60, false); err == nil || err.Error() != want {
			t.Fatalf("buildBuiltinBackupMachine(%s, startup): expected %q, got %v", vendor, want, err)
		}
		req := commandRequest{
			ReturnID:      "ret-startup-" + vendor,
			Operation:     "backup",
			DeviceUID:     "sr:1",
			Host:          "192.0.2.50",
			ConfigKind:    "startup",
			VendorSyntax:  vendor,
			SealedSecrets: mustSeal(t, key, "ret-startup-"+vendor, secretBundle{Username: "u", Password: "p"}),
		}
		payload, _ := json.Marshal(req)
		res := noDialExec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
		if res.Status != testFailed || res.Error != want {
			t.Fatalf("runReturn(%s, startup): expected failed %q, got status=%s err=%q", vendor, want, res.Status, res.Error)
		}
	}
}

func TestBannerEndingWithPromptCharDoesNotTruncateBackup(t *testing.T) {
	const cfgWithBanner = "hostname leaf01.example.net\n" +
		"banner motd ^C\n" +
		"Authorized access only #\n" +
		"^C\n" +
		"interface Ethernet1/1\n" +
		" description PostBannerLine\n"

	cfg, key := testConfigWithKey(t)
	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "", func(cmd string, out io.Writer) {
			switch strings.TrimSpace(cmd) {
			case "":
				_, _ = io.WriteString(out, "leaf01#\n")
			case testDisablePaging:
				_, _ = io.WriteString(out, "terminal length 0\nleaf01#\n")
			case testShowRunning:
				// Emit banner line ending in '#' as its own write boundary before the rest of the config.
				_, _ = io.WriteString(out, "show running-config\nhostname leaf01.example.net\nbanner motd ^C\nAuthorized access only #\n")
				time.Sleep(30 * time.Millisecond)
				_, _ = io.WriteString(out, "^C\ninterface Ethernet1/1\n description PostBannerLine\nleaf01#\n")
			}
		}), nil
	})

	req := commandRequest{
		ReturnID:      "ret-banner-hash",
		Operation:     "backup",
		DeviceUID:     "sr:leaf-banner",
		Host:          "192.0.2.15",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-banner-hash", secretBundle{Username: "u", Password: "p"}),
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != testSucceeded {
		t.Fatalf("expected succeeded, got %s (%s)", res.Status, res.Error)
	}
	if res.Body != cfgWithBanner {
		t.Fatalf("banner backup truncated or altered:\ngot:  %q\nwant: %q", res.Body, cfgWithBanner)
	}
}

func TestDurableTofuPinsSurviveRestartAndKnownHostsMatchesHostOnly(t *testing.T) {
	dir := t.TempDir()
	a1 := newNCMAddonWithStateDir(nil, dir)
	cfgBytes, _ := json.Marshal(map[string]any{
		"known_hosts": map[string]string{
			"192.0.2.40": "SHA256:hostOnlyPin",
		},
	})
	if res, err := a1.Configure(context.Background(), cfgBytes); err != nil || !res.Accepted {
		t.Fatalf("Configure failed: %+v err=%v", res, err)
	}

	if err := a1.verifyOrPinHostKey(hostKeyPolicyKnownHosts, "192.0.2.40:22", "", "SHA256:hostOnlyPin"); err != nil {
		t.Fatalf("expected host-only known_hosts pin to match host:port, got %v", err)
	}
	if err := a1.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.41:22", "", "SHA256:initialPin"); err != nil {
		t.Fatalf("expected initial TOFU pin to succeed, got %v", err)
	}

	// Simulate process restart with a fresh addon reading the same durable state_dir.
	a2 := newNCMAddonWithStateDir(nil, dir)
	if err := a2.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.41:22", "", "SHA256:initialPin"); err != nil {
		t.Fatalf("expected persisted TOFU pin to match after restart, got %v", err)
	}
	if err := a2.verifyOrPinHostKey(hostKeyPolicyTOFU, "192.0.2.41:22", "", "SHA256:differentPin"); !errors.Is(err, errHostKeyMismatch) {
		t.Fatalf("expected persisted TOFU pin to reject changed key after restart, got %v", err)
	}
}

func TestEnvelopeKeyRotationExpiredCommandAndReservedVariables(t *testing.T) {
	oldKey := bytes.Repeat([]byte{0x11}, 32)
	newKey := bytes.Repeat([]byte{0x22}, 32)
	cfg := defaultConfig()
	cfg.EnvelopeKeyB64 = base64.StdEncoding.EncodeToString(newKey)
	cfg.PreviousEnvelopeKeyB64 = base64.StdEncoding.EncodeToString(oldKey)
	aeads, err := compileEnvelopeKeys(cfg.candidateEnvelopeKeys())
	if err != nil {
		t.Fatalf("compileEnvelopeKeys: %v", err)
	}
	cfg.envelopeAEADs = aeads

	// 1. In-flight command sealed with previous epoch key unseals during rotation.
	env, err := sealSecrets(oldKey, "ret-rotated", secretBundle{Username: "u", Password: "p"})
	if err != nil {
		t.Fatalf("sealSecrets: %v", err)
	}
	bundle, err := unsealSecretsWithAEADs(cfg.envelopeAEADs, "ret-rotated", env)
	if err != nil || bundle.Username != "u" || bundle.Password != "p" {
		t.Fatalf("expected previous envelope key to unseal rotated command, got %+v err=%v", bundle, err)
	}

	// Invalid envelope key on Configure is rejected before publication without dropping prior valid keys.
	aCfg := newNCMAddonWithStateDir(nil, t.TempDir())
	validJSON, _ := json.Marshal(map[string]any{"envelope_key_b64": cfg.EnvelopeKeyB64})
	if cr, err := aCfg.Configure(context.Background(), validJSON); err != nil || !cr.Accepted {
		t.Fatalf("expected valid Configure accepted, got %+v err=%v", cr, err)
	}
	badJSON, _ := json.Marshal(map[string]any{"envelope_key_b64": "not-valid-base64!!!"})
	if cr, err := aCfg.Configure(context.Background(), badJSON); err != nil || cr.Accepted {
		t.Fatalf("expected invalid envelope_key_b64 rejected on Configure, got %+v err=%v", cr, err)
	}
	if len(aCfg.snapshotConfig().envelopeAEADs) == 0 {
		t.Fatalf("expected previously compiled envelopeAEADs preserved after rejected Configure")
	}

	// 2. Expired command fails without dialing.
	var dialed atomic.Int32
	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		dialed.Add(1)
		return sessionConn{}, errShouldNotDial
	})
	expiredReq := commandRequest{
		ReturnID:      "ret-expired",
		Operation:     "backup",
		DeviceUID:     "sr:1",
		Host:          "192.0.2.60",
		VendorSyntax:  "cisco_ios",
		ExpiresAtUnix: time.Now().Unix() - 10,
		SealedSecrets: mustSeal(t, newKey, "ret-expired", secretBundle{Username: "u", Password: "p"}),
	}
	payload, _ := json.Marshal(expiredReq)
	res := exec.runReturn(context.Background(), expiredReq.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != testFailed || res.Error != "command_expired" || dialed.Load() != 0 {
		t.Fatalf("expected expired command rejected without dial, got %+v dialed=%d", res, dialed.Load())
	}

	// 3. Reserved collector variable names (public and secret, including EnablePassword) and plaintext enable_password are rejected without dialing.
	for _, tc := range []struct {
		name    string
		req     commandRequest
		wantErr string
	}{
		{
			name: "public_username",
			req: commandRequest{
				ReturnID:      "ret-reserved-var",
				Operation:     "backup",
				DeviceUID:     "sr:1",
				Host:          "192.0.2.60",
				VendorSyntax:  "cisco_ios",
				Variables:     map[string]string{"Username": "spoof"},
				SealedSecrets: mustSeal(t, newKey, "ret-reserved-var", secretBundle{Username: "u", Password: "p"}),
			},
			wantErr: "reserved_variable_name",
		},
		{
			name: "public_enable_password",
			req: commandRequest{
				ReturnID:      "ret-reserved-en-pub",
				Operation:     "backup",
				DeviceUID:     "sr:1",
				Host:          "192.0.2.60",
				VendorSyntax:  "cisco_ios",
				Variables:     map[string]string{"enablePassword": "spoof"},
				SealedSecrets: mustSeal(t, newKey, "ret-reserved-en-pub", secretBundle{Username: "u", Password: "p"}),
			},
			wantErr: "reserved_variable_name",
		},
		{
			name: "secret_enable_password",
			req: commandRequest{
				ReturnID:     "ret-reserved-en-sec",
				Operation:    "backup",
				DeviceUID:    "sr:1",
				Host:         "192.0.2.60",
				VendorSyntax: "cisco_ios",
				SealedSecrets: mustSeal(t, newKey, "ret-reserved-en-sec", secretBundle{
					Username:        "u",
					Password:        "p",
					EnablePassword:  "real-enable",
					SecretVariables: map[string]string{"EnablePassword": "spoof-enable"},
				}),
			},
			wantErr: "reserved_variable_name",
		},
		{
			name: "plaintext_enable_password",
			req: commandRequest{
				ReturnID:       "ret-plain-enable",
				Operation:      "backup",
				DeviceUID:      "sr:1",
				Host:           "192.0.2.60",
				VendorSyntax:   "cisco_ios",
				EnablePassword: "plaintext-enable",
				SealedSecrets:  mustSeal(t, newKey, "ret-plain-enable", secretBundle{Username: "u", Password: "p"}),
			},
			wantErr: "plaintext_secrets_rejected",
		},
	} {
		rPayload, _ := json.Marshal(tc.req)
		rRes := exec.runReturn(context.Background(), tc.req.ReturnID, rPayload, cfg, func(_, _, _, _ string) error { return nil })
		if rRes.Status != testFailed || !strings.Contains(rRes.Error, tc.wantErr) || dialed.Load() != 0 {
			t.Fatalf("%s: expected %s without dial, got %+v dialed=%d", tc.name, tc.wantErr, rRes, dialed.Load())
		}
	}
}

func TestJournalKeepsServiceStateDirAndRetainsRecentRelayedEntries(t *testing.T) {
	dir1 := t.TempDir()
	dir2 := t.TempDir()
	a := newNCMAddonWithStateDir(nil, dir1)

	cfgJSON, _ := json.Marshal(map[string]any{"state_dir": dir2})
	cr, err := a.Configure(context.Background(), cfgJSON)
	if err != nil || !cr.Accepted {
		t.Fatalf("expected Configure to succeed while keeping service state dir, got %+v err=%v", cr, err)
	}
	if a.stateDir != dir1 || a.journal.path != filepath.Join(dir1, "returns-journal.json") {
		t.Fatalf("expected service-owned stateDir %q to remain unchanged, got %q / %q", dir1, a.stateDir, a.journal.path)
	}

	// Journal must retain relayed entries inside the 25h replay window even above maxRelayedRetained.
	j := a.journal
	now := time.Now().Unix()
	j.mu.Lock()
	for i := 0; i < maxRelayedRetained+10; i++ {
		id := "ret-recent-" + strconv.Itoa(i)
		j.entries[id] = &journalEntry{ReturnID: id, State: journalStateRelayed, UpdatedAt: now - 60}
	}
	j.entries["ret-old"] = &journalEntry{ReturnID: "ret-old", State: journalStateRelayed, UpdatedAt: now - int64(30*time.Hour/time.Second)}
	j.pruneRelayedLocked(now)
	_, hasRecent := j.entries["ret-recent-0"]
	_, hasOld := j.entries["ret-old"]
	j.mu.Unlock()

	if !hasRecent {
		t.Fatalf("expected recent relayed entry inside 25h replay window to be retained")
	}
	if hasOld {
		t.Fatalf("expected expired relayed entry (>25h) to be pruned")
	}
}

func TestHostnameTransitionDuringScriptAndJunosRestoreAndBackupTimeout(t *testing.T) {
	cfg, key := testConfigWithKey(t)

	// 1. IOS script that renames hostname from edge01 to edge02 mid-sequence succeeds.
	scriptFSM := `{
		"name": "rename-host",
		"parameters": {"default_timeout_ms": 5000, "global_timeout_ms": 15000},
		"state": [
			{
				"name": "Start",
				"send_first": "\n",
				"mode": "C_SEQUENCE",
				"case": [
					{"regexp": "[>#]\\s*$", "send": "terminal length 0\n"},
					{"regexp": "[>#]\\s*$", "send": "configure terminal\n"},
					{"regexp": "\\(config[^)]*\\)#\\s*$", "send": "hostname edge02\n"},
					{"regexp": "\\(config[^)]*\\)#\\s*$", "send": "interface Loopback0\n"},
					{"regexp": "\\(config[^)]*\\)#\\s*$", "send": "end\n"},
					{"regexp": "[>#]\\s*$", "goto": "Verify"}
				]
			},
			{
				"name": "Verify",
				"send_first": "\n",
				"mode": "C_ANY",
				"case": [
					{"regexp": "[>#]\\s*$", "result": "R_SUCCESS", "result_message": "ok", "goto": "End"}
				]
			}
		]
	}`

	hostName := "edge01"
	inConfig := false
	scriptExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		return newFakeDevice(t, "", func(cmd string, out io.Writer) {
			trimmed := strings.TrimSpace(cmd)
			switch {
			case trimmed == "":
				if inConfig {
					_, _ = io.WriteString(out, hostName+"(config)#\n")
				} else {
					_, _ = io.WriteString(out, hostName+"#\n")
				}
			case trimmed == testDisablePaging:
				_, _ = io.WriteString(out, trimmed+"\n"+hostName+"#\n")
			case trimmed == "configure terminal":
				inConfig = true
				_, _ = io.WriteString(out, trimmed+"\n"+hostName+"(config)#\n")
			case strings.HasPrefix(trimmed, "hostname "):
				hostName = strings.TrimSpace(strings.TrimPrefix(trimmed, "hostname "))
				_, _ = io.WriteString(out, trimmed+"\n"+hostName+"(config)#\n")
			case trimmed == "interface Loopback0":
				_, _ = io.WriteString(out, trimmed+"\n"+hostName+"(config-if)#\n")
			case trimmed == testEndCommand:
				inConfig = false
				_, _ = io.WriteString(out, trimmed+"\n"+hostName+"#\n")
			}
		}), nil
	})
	scriptExec.clock = nil

	scriptReq := commandRequest{
		ReturnID:      "ret-script-rename",
		Operation:     "script",
		DeviceUID:     "sr:edge01",
		Host:          "192.0.2.70",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		FSMJSON:       scriptFSM,
		SealedSecrets: mustSeal(t, key, "ret-script-rename", secretBundle{Username: "u", Password: "p"}),
	}
	sPayload, _ := json.Marshal(scriptReq)
	sRes := scriptExec.runReturn(context.Background(), scriptReq.ReturnID, sPayload, cfg, func(_, _, _, _ string) error { return nil })
	if sRes.Status != testSucceeded {
		t.Fatalf("expected hostname-changing script to succeed, got %s (%s)", sRes.Status, sRes.Error)
	}

	// 2. Junos literal restore changing host-name from junos01 to junos02 succeeds after commit.
	junosBody := "system {\n  host-name junos02;\n}\n"
	var gzBuf bytes.Buffer
	gw := gzip.NewWriter(&gzBuf)
	_, _ = gw.Write([]byte(junosBody))
	_ = gw.Close()
	sum := sha256.Sum256([]byte(junosBody))

	restoreExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer func() { _ = devOutW.Close() }()
			r := bufio.NewReader(devInR)
			jHost := "junos01"
			loading := false
			for {
				if loading {
					b, err := r.ReadByte()
					if err != nil {
						return
					}
					if b == 0x04 {
						loading = false
						_, _ = io.WriteString(devOutW, "load complete\n[edit]\nnetops@"+jHost+"#\n")
					}
					continue
				}
				line, err := r.ReadString('\n')
				if err != nil {
					return
				}
				trimmed := strings.TrimSpace(line)
				switch trimmed {
				case "":
					_, _ = io.WriteString(devOutW, "netops@"+jHost+">\n")
				case "set cli screen-length 0":
					_, _ = io.WriteString(devOutW, "Screen length set to 0\nnetops@"+jHost+">\n")
				case "configure":
					_, _ = io.WriteString(devOutW, "Entering configuration mode\n[edit]\nnetops@"+jHost+"#\n")
				case "load override terminal":
					loading = true
				case "commit and-quit":
					jHost = "junos02"
					_, _ = io.WriteString(devOutW, "commit complete\nExiting configuration mode\nnetops@"+jHost+">\n")
				}
			}
		}()
		return sessionConn{
			ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW},
			hostKeySHA256:   "SHA256:syntheticHostKeyFingerprintForTests000",
		}, nil
	})

	restoreReq := commandRequest{
		ReturnID:           "ret-junos-restore-rename",
		Operation:          "rollback",
		DeviceUID:          "sr:junos01",
		Host:               "192.0.2.71",
		ConfigKind:         "running",
		VendorSyntax:       vendorJunos,
		RestoreBodyGzipB64: base64.StdEncoding.EncodeToString(gzBuf.Bytes()),
		RestoreBodySHA256:  hex.EncodeToString(sum[:]),
		SealedSecrets:      mustSeal(t, key, "ret-junos-restore-rename", secretBundle{Username: "u", Password: "p"}),
	}
	rPayload, _ := json.Marshal(restoreReq)
	rRes := restoreExec.runReturn(context.Background(), restoreReq.ReturnID, rPayload, cfg, func(_, _, _, _ string) error { return nil })
	if rRes.Status != testSucceeded {
		t.Fatalf("expected hostname-changing junos restore to succeed, got %s (%s)", rRes.Status, rRes.Error)
	}

	// 3. Built-in backup machine uses the requested profile timeout instead of hardcoded 30s/60s.
	p, err := restoreExec.lookupVendorProfile("cisco_ios")
	if err != nil {
		t.Fatalf("lookupVendorProfile: %v", err)
	}
	m, _, err := buildBuiltinBackupMachine("cisco_ios", p, "running", p.PromptRegex, 180, false)
	if err != nil {
		t.Fatalf("buildBuiltinBackupMachine: %v", err)
	}
	if err := m.Build(); err != nil {
		t.Fatalf("buildBuiltinBackupMachine Build(): %v", err)
	}
	if m.Parameters.GlobalTimeout != 180*time.Second || m.Parameters.DefaultTimeout != 90*time.Second {
		t.Fatalf("expected 90s/180s machine timeouts, got default=%v global=%v",
			m.Parameters.DefaultTimeout, m.Parameters.GlobalTimeout)
	}
}

func TestPromptProbeFailsOnVendorCLIErrorBeforePrompt(t *testing.T) {
	cfg, key := testConfigWithKey(t)

	errExec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer func() { _ = devOutW.Close() }()
			r := bufio.NewReader(devInR)
			if _, err := r.ReadString('\n'); err != nil {
				return
			}
			_, _ = io.WriteString(devOutW, "% Authorization failed.\nedge01#\n")
		}()
		return sessionConn{
			ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW},
			hostKeySHA256:   "SHA256:syntheticHostKeyFingerprintForTests000",
		}, nil
	})

	req := commandRequest{
		ReturnID:      "ret-probe-cli-error",
		Operation:     "backup",
		DeviceUID:     "sr:edge01",
		Host:          "192.0.2.72",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-probe-cli-error", secretBundle{Username: "netops", Password: "synth-pass-99"}),
	}
	payload, _ := json.Marshal(req)
	res := errExec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != "failed" {
		t.Fatalf("expected prompt probe CLI error to fail execution, got status=%s err=%q", res.Status, res.Error)
	}
	if !strings.Contains(res.Error, "CLI error during prompt probe") {
		t.Fatalf("expected prompt probe CLI error message, got %q", res.Error)
	}
}

func TestQueuedCommandExpiredWhileWaitingForSessionCapacityDoesNotDial(t *testing.T) {
	key, keyB64 := testEnvelopeKey()
	blockDial := make(chan struct{})
	firstStarted := make(chan struct{})
	var secondDialed atomic.Int32

	exec := newExecutor(func(_ context.Context, req commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		if req.ReturnID == "ret-q-1" {
			close(firstStarted)
			<-blockDial
			return sessionConn{}, errSSHFailed
		}
		secondDialed.Add(1)
		return sessionConn{}, errShouldNotDial
	})

	a := newNCMAddonWithStateDir(exec, t.TempDir())
	cfgBytes, _ := json.Marshal(map[string]any{
		"envelope_key_b64":        keyB64,
		"max_concurrent_sessions": 1,
	})
	if res, err := a.Configure(context.Background(), cfgBytes); err != nil || !res.Accepted {
		t.Fatalf("Configure: res=%+v err=%v", res, err)
	}

	req1 := commandRequest{
		ReturnID:      "ret-q-1",
		Operation:     "backup",
		DeviceUID:     "sr:edge01",
		Host:          "192.0.2.80",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		ExpiresAtUnix: time.Now().Unix() + 60,
		SealedSecrets: mustSeal(t, key, "ret-q-1", secretBundle{Username: "netops", Password: "synth-pass-1"}),
	}
	req2 := commandRequest{
		ReturnID:      "ret-q-2",
		Operation:     "script",
		DeviceUID:     "sr:edge02",
		Host:          "192.0.2.81",
		ConfigKind:    "running",
		VendorSyntax:  "cisco_ios",
		ExpiresAtUnix: time.Now().Unix() + 1,
		SealedSecrets: mustSeal(t, key, "ret-q-2", secretBundle{Username: "netops", Password: "synth-pass-2"}),
	}
	p1, _ := json.Marshal(req1)
	p2, _ := json.Marshal(req2)

	returns := make(chan *addon.RecordReturnFrame, 2)
	returns <- &addon.RecordReturnFrame{ReturnId: req1.ReturnID, Payload: p1}
	returns <- &addon.RecordReturnFrame{ReturnId: req2.ReturnID, Payload: p2}
	close(returns)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	acks, err := a.StreamRecordReturns(ctx, returns)
	if err != nil {
		t.Fatalf("StreamRecordReturns: %v", err)
	}
	for range 2 {
		<-acks
	}
	<-firstStarted
	// Expiry is inclusive at Unix-second precision. Release in the first expired second.
	time.Sleep(time.Until(time.Unix(req2.ExpiresAtUnix+1, 0)))
	close(blockDial)
	a.wg.Wait()

	if secondDialed.Load() != 0 {
		t.Fatalf("expected expired queued command not to dial, got %d dials", secondDialed.Load())
	}
	frames, _ := a.records.after(0)
	foundExpired := false
	for _, f := range frames {
		var chunk relayChunk
		if err := json.Unmarshal(f.GetPayload(), &chunk); err == nil && chunk.ReturnID == "ret-q-2" {
			if chunk.Status != testFailed || chunk.Error != "command_expired" {
				t.Fatalf("expected ret-q-2 failed/command_expired, got %s/%s", chunk.Status, chunk.Error)
			}
			foundExpired = true
		}
	}
	if !foundExpired {
		t.Fatalf("expected command_expired relay chunk for ret-q-2")
	}
}

func TestJunosRestoreRejectsPreambleErrorBeforeConfigure(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	var gz bytes.Buffer
	zw := gzip.NewWriter(&gz)
	const body = "system {\n    host-name cr02.example.net;\n}\n"
	_, _ = zw.Write([]byte(body))
	_ = zw.Close()
	sum := sha256.Sum256([]byte(body))

	var sentMu sync.Mutex
	var sentCommands []string
	exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
		devInR, addonOutW := io.Pipe()
		addonInR, devOutW := io.Pipe()
		go func() {
			defer func() { _ = devOutW.Close() }()
			buf := make([]byte, 4096)
			var acc strings.Builder
			for {
				n, err := devInR.Read(buf)
				if n > 0 {
					acc.Write(buf[:n])
					for strings.Contains(acc.String(), "\n") {
						line, rest, _ := strings.Cut(acc.String(), "\n")
						acc.Reset()
						acc.WriteString(rest)
						cmd := strings.TrimSpace(line)
						if cmd != "" {
							sentMu.Lock()
							sentCommands = append(sentCommands, cmd)
							sentMu.Unlock()
						}
						if cmd == "set cli screen-length 0" {
							_, _ = io.WriteString(devOutW, "error: unknown command\nuser@cr02> ")
						} else {
							_, _ = io.WriteString(devOutW, "user@cr02> ")
						}
					}
				}
				if err != nil {
					return
				}
			}
		}()
		return sessionConn{ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW}}, nil
	})

	req := commandRequest{
		ReturnID:           "ret-junos-preamble-err",
		Operation:          "rollback",
		DeviceUID:          "sr:cr-2",
		Host:               "192.0.2.22",
		VendorSyntax:       "juniper_junos",
		RestoreBodyGzipB64: base64.StdEncoding.EncodeToString(gz.Bytes()),
		RestoreBodySHA256:  hex.EncodeToString(sum[:]),
		SealedSecrets:      mustSeal(t, key, "ret-junos-preamble-err", secretBundle{Username: t.Name() + "-u", Password: t.Name() + "-p"}),
	}
	payload, _ := json.Marshal(req)
	res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
	if res.Status != testFailed {
		t.Fatalf("expected failed restore on preamble error, got status=%s err=%q", res.Status, res.Error)
	}
	sentMu.Lock()
	defer sentMu.Unlock()
	for _, cmd := range sentCommands {
		if strings.Contains(cmd, "configure") || strings.Contains(cmd, "load override") || strings.Contains(cmd, "commit") {
			t.Fatalf("restore must abort before %q after preamble error; sent=%v", cmd, sentCommands)
		}
	}
}

func TestEnableModeElevatesRedactsAndFailsOnBadEnablePassword(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	enableSecret := t.Name() + "-enable-ok"
	wrongEnableSecret := t.Name() + "-enable-bad"
	loginUser := t.Name() + "-u"
	loginPass := t.Name() + "-p"

	newEnableFake := func(acceptEnable bool) *executor {
		return newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
			devInR, addonOutW := io.Pipe()
			addonInR, devOutW := io.Pipe()
			go func() {
				defer func() { _ = devOutW.Close() }()
				buf := make([]byte, 4096)
				var acc strings.Builder
				enabled := false
				awaitEnablePw := false
				for {
					n, err := devInR.Read(buf)
					if n > 0 {
						acc.Write(buf[:n])
						for strings.Contains(acc.String(), "\n") {
							line, rest, _ := strings.Cut(acc.String(), "\n")
							acc.Reset()
							acc.WriteString(rest)
							cmd := strings.TrimSpace(line)
							switch {
							case awaitEnablePw:
								awaitEnablePw = false
								if acceptEnable && cmd == enableSecret {
									enabled = true
									_, _ = io.WriteString(devOutW, "\nedge01# ")
								} else {
									_, _ = io.WriteString(devOutW, "\n% Bad secrets\nedge01> ")
								}
							case cmd == "enable":
								awaitEnablePw = true
								_, _ = io.WriteString(devOutW, "Password: ")
							case cmd == "terminal length 0":
								_, _ = io.WriteString(devOutW, "edge01# ")
							case cmd == "show running-config":
								_, _ = io.WriteString(devOutW, "hostname edge01.example.net\nend\nedge01# ")
							case enabled:
								_, _ = io.WriteString(devOutW, "edge01# ")
							default:
								_, _ = io.WriteString(devOutW, "edge01> ")
							}
						}
					}
					if err != nil {
						return
					}
				}
			}()
			return sessionConn{ReadWriteCloser: &pipeRWC{r: addonInR, w: addonOutW}}, nil
		})
	}

	okReq := commandRequest{
		ReturnID:     "ret-enable-ok",
		Operation:    "backup",
		DeviceUID:    "sr:edge-en-1",
		Host:         "192.0.2.30",
		ConfigKind:   "running",
		VendorSyntax: "cisco_ios",
		SealedSecrets: mustSeal(t, key, "ret-enable-ok", secretBundle{
			Username:       loginUser,
			Password:       loginPass,
			EnablePassword: enableSecret,
		}),
	}
	okPayload, _ := json.Marshal(okReq)
	okRes := newEnableFake(true).runReturn(context.Background(), okReq.ReturnID, okPayload, cfg, func(_, _, _, _ string) error { return nil })
	if okRes.Status != testSucceeded {
		t.Fatalf("expected enable-elevated backup to succeed, got status=%s err=%q trace=%q", okRes.Status, okRes.Error, okRes.TraceRedacted)
	}
	if !strings.Contains(okRes.Body, "hostname edge01.example.net") {
		t.Fatalf("unexpected backup body: %q", okRes.Body)
	}
	if strings.Contains(okRes.TraceRedacted, enableSecret) {
		t.Fatalf("enable password leaked into trace: %q", okRes.TraceRedacted)
	}

	badReq := okReq
	badReq.ReturnID = "ret-enable-bad"
	badReq.SealedSecrets = mustSeal(t, key, "ret-enable-bad", secretBundle{
		Username:       loginUser,
		Password:       loginPass,
		EnablePassword: wrongEnableSecret,
	})
	badPayload, _ := json.Marshal(badReq)
	badRes := newEnableFake(false).runReturn(context.Background(), badReq.ReturnID, badPayload, cfg, func(_, _, _, _ string) error { return nil })
	if badRes.Status != testFailed || !strings.HasPrefix(badRes.Error, "enable_auth_failed:") {
		t.Fatalf("expected enable_auth_failed, got status=%s err=%q", badRes.Status, badRes.Error)
	}
	if strings.Contains(badRes.Error, wrongEnableSecret) || strings.Contains(badRes.TraceRedacted, wrongEnableSecret) {
		t.Fatalf("bad enable password leaked into result: err=%q trace=%q", badRes.Error, badRes.TraceRedacted)
	}
}

func TestCaptureImplicitDefaultsExecutesShowRunningAllAndPropagatesToRelayChunks(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	const synthConfig = "hostname leaf01.example.net\nservice password-encryption\n"

	for _, tc := range []struct {
		vendor      string
		prompt      string
		disablePage string
		wantCmd     string
	}{
		{vendor: "cisco_ios", prompt: "leaf01#", disablePage: "terminal length 0", wantCmd: "show running-config all"},
		{vendor: "cisco_nxos", prompt: "nx01#", disablePage: "terminal length 0", wantCmd: "show running-config all"},
		{vendor: "arista_eos", prompt: "eos01#", disablePage: "terminal length 0", wantCmd: "show running-config all"},
		{vendor: "juniper_junos", prompt: "netops@cr01>", disablePage: "set cli screen-length 0", wantCmd: "show configuration | display inheritance | no-more"},
	} {
		t.Run(tc.vendor, func(t *testing.T) {
			var observedCmd atomic.Value
			exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
				return newFakeDevice(t, "", func(cmd string, out io.Writer) {
					trimmed := strings.TrimSpace(cmd)
					switch trimmed {
					case "":
						_, _ = io.WriteString(out, tc.prompt+"\n")
					case tc.disablePage:
						_, _ = io.WriteString(out, tc.disablePage+"\n"+tc.prompt+"\n")
					case tc.wantCmd:
						observedCmd.Store(trimmed)
						_, _ = io.WriteString(out, tc.wantCmd+"\n"+synthConfig+tc.prompt+"\n")
					}
				}), nil
			})
			exec.clock = nil

			req := commandRequest{
				ReturnID:                "ret-implicit-" + tc.vendor,
				Operation:               "backup",
				DeviceUID:               "sr:implicit-1",
				Host:                    "192.0.2.90",
				ConfigKind:              "running",
				VendorSyntax:            tc.vendor,
				CaptureImplicitDefaults: true,
				SealedSecrets:           mustSeal(t, key, "ret-implicit-"+tc.vendor, secretBundle{Username: "u", Password: "p"}),
			}
			payload, _ := json.Marshal(req)
			res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
			if res.Status != testSucceeded {
				t.Fatalf("%s: expected succeeded, got %s (%s)", tc.vendor, res.Status, res.Error)
			}
			if gotCmd, _ := observedCmd.Load().(string); gotCmd != tc.wantCmd {
				t.Fatalf("%s: expected command %q, got %q", tc.vendor, tc.wantCmd, gotCmd)
			}
			if !res.IncludesImplicitDefaults {
				t.Fatalf("%s: expected IncludesImplicitDefaults=true on executionResult", tc.vendor)
			}
			if res.Body != synthConfig {
				t.Fatalf("%s: expected verbatim body %q, got %q", tc.vendor, synthConfig, res.Body)
			}

			s := newSpool(1, nil)
			if err := enqueueChunkedForTest(s, res, defaultRawChunkBytes); err != nil {
				t.Fatalf("%s: enqueueChunkedForTest: %v", tc.vendor, err)
			}
			frames, _ := s.after(0)
			if len(frames) != 1 {
				t.Fatalf("%s: expected 1 relay chunk, got %d", tc.vendor, len(frames))
			}
			var chunk relayChunk
			if err := json.Unmarshal(frames[0].GetPayload(), &chunk); err != nil {
				t.Fatalf("%s: unmarshal chunk: %v", tc.vendor, err)
			}
			if !chunk.IncludesImplicitDefaults {
				t.Fatalf("%s: expected IncludesImplicitDefaults=true on relayChunk", tc.vendor)
			}
		})
	}

	// Vendors without show_running_all, startup config kind, and capture_implicit_defaults=false
	// fall back cleanly with IncludesImplicitDefaults=false.
	t.Run("fallbacks", func(t *testing.T) {
		profiles := loadVendorCatalog()
		if len(profiles) != 7 {
			t.Fatalf("expected 7 supported SSH vendors, got %d", len(profiles))
		}
		if cmd, inc, err := showCommandForWithOptions("vyos", profiles["vyos"], "running", true); err != nil || inc || cmd != "show configuration commands | no-more" {
			t.Fatalf("vyos fallback mismatch: cmd=%q inc=%v err=%v", cmd, inc, err)
		}
		if cmd, inc, err := showCommandForWithOptions("cisco_ios", profiles["cisco_ios"], "startup", true); err != nil || inc || cmd != "show startup-config" {
			t.Fatalf("cisco_ios startup fallback mismatch: cmd=%q inc=%v err=%v", cmd, inc, err)
		}
		if cmd, inc, err := showCommandForWithOptions("cisco_ios", profiles["cisco_ios"], "running", false); err != nil || inc || cmd != "show running-config" {
			t.Fatalf("cisco_ios default running mismatch: cmd=%q inc=%v err=%v", cmd, inc, err)
		}
	})

	t.Run("custom_fsm_preserves_show_running", func(t *testing.T) {
		customFSM := `{
			"name": "custom-ios-backup",
			"parameters": {"default_timeout_ms": 5000, "global_timeout_ms": 15000},
			"state": [
				{
					"name": "Start",
					"send_first": "\n",
					"mode": "C_SEQUENCE",
					"case": [
						{"regexp": "#\\s*$", "send": "terminal length 0\n"},
						{"regexp": "#\\s*$", "send": "show running-config\n"},
						{"regexp": "#\\s*$", "result": "R_SUCCESS", "result_message": "custom backup complete", "goto": "End"}
					]
				}
			]
		}`
		exec := newExecutor(func(_ context.Context, _ commandRequest, _ resolvedSecrets, _ hostKeyVerifier) (sessionConn, error) {
			return newFakeDevice(t, "", func(cmd string, out io.Writer) {
				switch strings.TrimSpace(cmd) {
				case "":
					_, _ = io.WriteString(out, "leaf01#\n")
				case testDisablePaging:
					_, _ = io.WriteString(out, "terminal length 0\nleaf01#\n")
				case testShowRunning:
					_, _ = io.WriteString(out, "show running-config\n"+synthConfig+"leaf01#\n")
				}
			}), nil
		})
		exec.clock = nil

		req := commandRequest{
			ReturnID:                "ret-custom-implicit",
			Operation:               "backup",
			DeviceUID:               "sr:custom-1",
			Host:                    "192.0.2.91",
			ConfigKind:              "running",
			VendorSyntax:            "cisco_ios",
			FSMJSON:                 customFSM,
			CaptureImplicitDefaults: true,
			SealedSecrets:           mustSeal(t, key, "ret-custom-implicit", secretBundle{Username: "u", Password: "p"}),
		}
		payload, _ := json.Marshal(req)
		res := exec.runReturn(context.Background(), req.ReturnID, payload, cfg, func(_, _, _, _ string) error { return nil })
		if res.Status != testSucceeded {
			t.Fatalf("custom backup FSM failed: %s", res.Error)
		}
		if res.IncludesImplicitDefaults {
			t.Fatalf("expected IncludesImplicitDefaults=false for custom backup FSM")
		}
		if res.Body != synthConfig {
			t.Fatalf("custom backup body mismatch: got %q want %q", res.Body, synthConfig)
		}
	})
}
