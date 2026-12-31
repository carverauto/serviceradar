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
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/chasm/go/chasm"
	pb "github.com/google/chasm/go/proto/chasm/v1"
	"golang.org/x/crypto/ssh"
	"google.golang.org/protobuf/encoding/protojson"
)

const (
	hostKeyPolicyKnownHosts = "known_hosts"
	hostKeyPolicyTOFU       = "trust_on_first_use"
	hostKeyPolicySkipVerify = "skip_verify"
)

var errHostKeyMismatch = errors.New("ssh_host_key_mismatch")

type commandRequest struct {
	ReturnID         string            `json:"return_id"`
	Operation        string            `json:"operation"`
	DeviceUID        string            `json:"device_uid"`
	Host             string            `json:"host"`
	Port             int               `json:"port"`
	Transport        string            `json:"transport"`
	ConfigKind       string            `json:"config_kind"`
	VendorSyntax     string            `json:"vendor_syntax"`
	SSHHostKeyPolicy string            `json:"ssh_host_key_policy"`
	ExpectedHostKey  string            `json:"expected_host_key"`
	Username         string            `json:"username"`
	Password         string            `json:"password"`
	PrivateKeyPEM    string            `json:"private_key_pem"`
	SecretVariables  map[string]string `json:"secret_variables"`
	Variables        map[string]string `json:"variables"`
	FSMJSON          string            `json:"fsm_json"`
	TimeoutSeconds   int               `json:"timeout_seconds"`
}

type executionResult struct {
	ReturnID      string
	Operation     string
	DeviceUID     string
	ConfigKind    string
	VendorSyntax  string
	Status        string
	Error         string
	HostKeySHA256 string
	Body          string
	TraceRedacted string
}

type hostKeyVerifier func(policy, addr, expected, presented string) error

type sessionConn struct {
	io.ReadWriteCloser
	hostKeySHA256 string
}

type dialerFunc func(ctx context.Context, req commandRequest, verify hostKeyVerifier) (sessionConn, error)

type executor struct {
	dial  dialerFunc
	clock chasm.Clock
}

func newExecutor(dial dialerFunc) *executor {
	if dial == nil {
		dial = defaultDial
	}
	return &executor{dial: dial}
}

func (e *executor) runReturn(
	parent context.Context,
	envelopeReturnID string,
	payload []byte,
	cfg ncmConfig,
	verify hostKeyVerifier,
) executionResult {
	var req commandRequest
	if err := json.Unmarshal(payload, &req); err != nil {
		return executionResult{
			ReturnID: envelopeReturnID,
			Status:   "failed",
			Error:    fmt.Sprintf("invalid_command_json: %v", err),
		}
	}
	if req.ReturnID == "" {
		req.ReturnID = envelopeReturnID
	}
	if req.ConfigKind == "" {
		req.ConfigKind = "running"
	}
	if req.Operation == "" {
		req.Operation = "backup"
	}
	if req.Transport == "" {
		req.Transport = "ssh"
	}
	if req.Port <= 0 {
		if req.Transport == "telnet" {
			req.Port = 23
		} else {
			req.Port = 22
		}
	}
	if req.VendorSyntax == "" {
		req.VendorSyntax = "cisco_ios"
	}

	timeoutSec := req.TimeoutSeconds
	if timeoutSec <= 0 {
		timeoutSec = cfg.DefaultTimeoutSeconds
	}
	ctx, cancel := context.WithTimeout(parent, time.Duration(timeoutSec)*time.Second)
	defer cancel()

	machine, err := buildMachine(req, e.clock)
	if err != nil {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        err.Error(),
		}
	}

	conn, err := e.dial(ctx, req, verify)
	if err != nil {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        err.Error(),
		}
	}
	defer conn.Close()

	// Capture raw verbatim device output separately from Chasm's redacted
	// History.Buffer so backups retain AAA/SNMP/BGP/TACACS/local secrets intact
	// while execution traces redact collector login credentials and secret runtime vars.
	recorder := &recordingReader{r: conn}
	buf := &chasm.Buffer{
		In:            recorder,
		Out:           conn,
		Clock:         e.clock,
		BufferSize:    512 * 1024,
		ChunkSize:     16 * 1024,
		ChunkInterval: 20 * time.Millisecond,
	}
	buf.Start(ctx)
	buf.Next()

	if err := machine.Start(ctx, buf); err != nil {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         err.Error(),
			HostKeySHA256: conn.hostKeySHA256,
		}
	}

	trace := redactAllSecrets(machine.History.Buffer, req)
	if machine.Result != chasm.ResultSuccess {
		errMsg := machine.ResultMessage
		if errMsg == "" {
			errMsg = machine.Result.String()
		}
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         redactAllSecrets(errMsg, req),
			HostKeySHA256: conn.hostKeySHA256,
			TraceRedacted: trace,
		}
	}

	return executionResult{
		ReturnID:      req.ReturnID,
		Operation:     req.Operation,
		DeviceUID:     req.DeviceUID,
		ConfigKind:    req.ConfigKind,
		VendorSyntax:  req.VendorSyntax,
		Status:        "succeeded",
		HostKeySHA256: conn.hostKeySHA256,
		Body:          recorder.String(),
		TraceRedacted: trace,
	}
}

func buildMachine(req commandRequest, clock chasm.Clock) (*chasm.Machine, error) {
	fsmText := req.FSMJSON
	if strings.TrimSpace(fsmText) == "" {
		fsmText = builtinVendorFSM(req.VendorSyntax, req.ConfigKind)
	}

	pm := &pb.Machine{}
	if err := protojson.Unmarshal([]byte(fsmText), pm); err != nil {
		return nil, fmt.Errorf("invalid_chasm_fsm: %w", err)
	}

	m := chasm.FromProto(pm)
	if m.Parameters.Variables == nil {
		m.Parameters.Variables = map[string]*chasm.Variable{}
	}

	// Inject non-secret variables first.
	for k, v := range req.Variables {
		m.Parameters.Variables[k] = &chasm.Variable{Name: k, Value: v, Secret: false}
	}
	if req.Username != "" {
		m.Parameters.Variables["Username"] = &chasm.Variable{Name: "Username", Value: req.Username, Secret: false}
	}

	// Inject collector credentials and secret runtime variables with Secret: true
	// so Chasm redacts them from History.Buffer and HistoryProto.
	if req.Password != "" {
		m.Parameters.Variables["Password"] = &chasm.Variable{Name: "Password", Value: req.Password, Secret: true}
	}
	if req.PrivateKeyPEM != "" {
		m.Parameters.Variables["PrivateKey"] = &chasm.Variable{Name: "PrivateKey", Value: req.PrivateKeyPEM, Secret: true}
	}
	for k, v := range req.SecretVariables {
		m.Parameters.Variables[k] = &chasm.Variable{Name: k, Value: v, Secret: true}
	}

	m.Clock = clock
	if err := m.Build(); err != nil {
		return nil, fmt.Errorf("chasm_build_failed: %w", err)
	}
	return &m, nil
}

func redactAllSecrets(text string, req commandRequest) string {
	out := text
	if req.Password != "" {
		out = strings.ReplaceAll(out, req.Password, chasm.RedactionString)
	}
	if req.PrivateKeyPEM != "" {
		out = strings.ReplaceAll(out, req.PrivateKeyPEM, chasm.RedactionString)
	}
	for _, secretVal := range req.SecretVariables {
		if secretVal != "" {
			out = strings.ReplaceAll(out, secretVal, chasm.RedactionString)
		}
	}
	return out
}

type recordingReader struct {
	r   io.Reader
	mu  sync.Mutex
	buf bytes.Buffer
}

func (rr *recordingReader) Read(p []byte) (int, error) {
	n, err := rr.r.Read(p)
	if n > 0 {
		rr.mu.Lock()
		rr.buf.Write(p[:n])
		rr.mu.Unlock()
	}
	return n, err
}

func (rr *recordingReader) String() string {
	rr.mu.Lock()
	defer rr.mu.Unlock()
	return rr.buf.String()
}

func defaultDial(ctx context.Context, req commandRequest, verify hostKeyVerifier) (sessionConn, error) {
	addr := net.JoinHostPort(req.Host, strconv.Itoa(req.Port))
	if req.Transport == "telnet" {
		d := net.Dialer{}
		conn, err := d.DialContext(ctx, "tcp", addr)
		if err != nil {
			return sessionConn{}, fmt.Errorf("telnet_dial_failed: %w", err)
		}
		return sessionConn{ReadWriteCloser: &telnetStripper{Conn: conn}}, nil
	}

	var authMethods []ssh.AuthMethod
	if req.PrivateKeyPEM != "" {
		signer, err := ssh.ParsePrivateKey([]byte(req.PrivateKeyPEM))
		if err != nil {
			return sessionConn{}, fmt.Errorf("invalid_ssh_private_key: %w", err)
		}
		authMethods = append(authMethods, ssh.PublicKeys(signer))
	}
	if req.Password != "" {
		authMethods = append(authMethods, ssh.Password(req.Password))
	}

	var presentedFingerprint string
	hostKeyCB := func(_ string, _ net.Addr, key ssh.PublicKey) error {
		presentedFingerprint = ssh.FingerprintSHA256(key)
		return verify(req.SSHHostKeyPolicy, addr, req.ExpectedHostKey, presentedFingerprint)
	}

	sshCfg := &ssh.ClientConfig{
		User:            req.Username,
		Auth:            authMethods,
		HostKeyCallback: hostKeyCB,
	}

	var d net.Dialer
	rawConn, err := d.DialContext(ctx, "tcp", addr)
	if err != nil {
		return sessionConn{}, fmt.Errorf("ssh_dial_failed: %w", err)
	}
	c, chans, reqs, err := ssh.NewClientConn(rawConn, addr, sshCfg)
	if err != nil {
		_ = rawConn.Close()
		if errors.Is(err, errHostKeyMismatch) {
			return sessionConn{}, errHostKeyMismatch
		}
		return sessionConn{}, fmt.Errorf("ssh_handshake_failed: %w", err)
	}
	client := ssh.NewClient(c, chans, reqs)
	sess, err := client.NewSession()
	if err != nil {
		_ = client.Close()
		return sessionConn{}, fmt.Errorf("ssh_session_failed: %w", err)
	}
	if err := sess.RequestPty("vt100", 40, 200, ssh.TerminalModes{ssh.ECHO: 0}); err != nil {
		_ = sess.Close()
		_ = client.Close()
		return sessionConn{}, fmt.Errorf("ssh_pty_failed: %w", err)
	}
	stdin, err := sess.StdinPipe()
	if err != nil {
		_ = sess.Close()
		_ = client.Close()
		return sessionConn{}, fmt.Errorf("ssh_stdin_failed: %w", err)
	}
	stdout, err := sess.StdoutPipe()
	if err != nil {
		_ = sess.Close()
		_ = client.Close()
		return sessionConn{}, fmt.Errorf("ssh_stdout_failed: %w", err)
	}
	if err := sess.Shell(); err != nil {
		_ = sess.Close()
		_ = client.Close()
		return sessionConn{}, fmt.Errorf("ssh_shell_failed: %w", err)
	}

	return sessionConn{
		ReadWriteCloser: &sshShellRW{
			client: client,
			sess:   sess,
			stdin:  stdin,
			stdout: stdout,
		},
		hostKeySHA256: presentedFingerprint,
	}, nil
}

type sshShellRW struct {
	client *ssh.Client
	sess   *ssh.Session
	stdin  io.WriteCloser
	stdout io.Reader
}

func (s *sshShellRW) Read(p []byte) (int, error)  { return s.stdout.Read(p) }
func (s *sshShellRW) Write(p []byte) (int, error) { return s.stdin.Write(p) }
func (s *sshShellRW) Close() error {
	_ = s.stdin.Close()
	_ = s.sess.Close()
	return s.client.Close()
}

// telnetStripper strips RFC 854 IAC negotiation sequences from raw TCP streams.
type telnetStripper struct {
	net.Conn
}

func (t *telnetStripper) Read(p []byte) (int, error) {
	raw := make([]byte, len(p))
	n, err := t.Conn.Read(raw)
	if n == 0 {
		return 0, err
	}
	out := p[:0]
	for i := 0; i < n; i++ {
		if raw[i] == 0xff && i+2 < n { // IAC + verb + option
			i += 2
			continue
		}
		out = append(out, raw[i])
	}
	return len(out), err
}
