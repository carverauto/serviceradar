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

var (
	errHostKeyMismatch = errors.New("ssh_host_key_mismatch")
	errPromptNotFound  = errors.New("session_prompt_not_observed")
)

const (
	hostKeyPolicyKnownHosts = "known_hosts"
	hostKeyPolicyTOFU       = "trust_on_first_use"
	hostKeyPolicySkipVerify = "skip_verify"
)

type hostKeyVerifier func(policy, addr, expected, presented string) error

type sessionConn struct {
	io.ReadWriteCloser
	hostKeySHA256 string
}

type dialerFunc func(ctx context.Context, req commandRequest, creds resolvedSecrets, verify hostKeyVerifier) (sessionConn, error)

func newSessionBuffer(ctx context.Context, rw io.ReadWriter, clock chasm.Clock) *chasm.Buffer {
	buf := &chasm.Buffer{
		In:            rw,
		Out:           rw,
		Clock:         clock,
		BufferSize:    512 * 1024,
		ChunkSize:     16 * 1024,
		ChunkInterval: 20 * time.Millisecond,
	}
	buf.Start(ctx)
	buf.Next()
	return buf
}

func probeSessionPrompt(
	ctx context.Context,
	buf *chasm.Buffer,
	vendorSyntax string,
	profile vendorProfile,
	clock chasm.Clock,
	timeoutSeconds int,
) (sessionPrompts, error) {
	captureRE, err := promptCaptureRegexForVendor(vendorSyntax, profile)
	if err != nil {
		return sessionPrompts{}, err
	}
	if timeoutSeconds <= 0 {
		timeoutSeconds = 15
	}
	stateTimeoutMs := timeoutSeconds * 1000
	def := map[string]any{
		"name":        "probe-session-prompt",
		"description": "Native Chasm prompt-capture FSM",
		"parameters": map[string]any{
			"default_timeout_ms": stateTimeoutMs,
			"global_timeout_ms":  stateTimeoutMs + 1000,
			"variable": []map[string]any{
				{"name": "ObservedPrompt", "value": "", "secret": false},
			},
		},
		"state": []map[string]any{
			{
				"name":       "Start",
				"send_first": "\n",
				"mode":       "C_ANY",
				"case": []map[string]any{
					{
						"regexp":         captureRE,
						"result":         "R_SUCCESS",
						"result_message": "prompt captured",
						"goto":           "End",
					},
				},
			},
		},
	}
	raw, err := marshalProtoMachine(def)
	if err != nil {
		return sessionPrompts{}, err
	}
	m := chasm.FromProto(raw)
	m.Clock = clock
	if err := m.Build(); err != nil {
		return sessionPrompts{}, fmt.Errorf("prompt_probe_build_failed: %w", err)
	}
	if err := m.Start(ctx, buf); err != nil {
		return sessionPrompts{}, err
	}
	if m.Result != chasm.ResultSuccess {
		if m.ResultMessage != "" {
			return sessionPrompts{}, fmt.Errorf("%w: %s", errPromptNotFound, m.ResultMessage)
		}
		return sessionPrompts{}, fmt.Errorf("%w: %s", errPromptNotFound, m.Result.String())
	}
	var observed string
	if m.Runtime != nil {
		if v := m.Runtime.V["ObservedPrompt"]; v != nil {
			observed = strings.TrimSpace(v.Value)
		}
	}
	if observed == "" {
		return sessionPrompts{}, errPromptNotFound
	}
	return deriveSessionPrompts(vendorSyntax, profile, observed), nil
}

func marshalProtoMachine(def map[string]any) (*pb.Machine, error) {
	encoded, err := protojsonMarshal(def)
	if err != nil {
		return nil, err
	}
	pm := &pb.Machine{}
	if err := protojson.Unmarshal(encoded, pm); err != nil {
		return nil, fmt.Errorf("invalid_chasm_fsm: %w", err)
	}
	return pm, nil
}

func defaultDial(ctx context.Context, req commandRequest, creds resolvedSecrets, verify hostKeyVerifier) (sessionConn, error) {
	addr := net.JoinHostPort(req.Host, strconv.Itoa(req.Port))

	var authMethods []ssh.AuthMethod
	if creds.PrivateKeyPEM != "" {
		signer, err := ssh.ParsePrivateKey([]byte(creds.PrivateKeyPEM))
		if err != nil {
			return sessionConn{}, fmt.Errorf("invalid_ssh_private_key: %w", err)
		}
		authMethods = append(authMethods, ssh.PublicKeys(signer))
	}
	if creds.Password != "" {
		authMethods = append(authMethods, ssh.Password(creds.Password))
	}

	var presentedFingerprint string
	hostKeyCB := func(_ string, _ net.Addr, key ssh.PublicKey) error {
		presentedFingerprint = ssh.FingerprintSHA256(key)
		return verify(req.SSHHostKeyPolicy, addr, req.ExpectedHostKey, presentedFingerprint)
	}

	sshCfg := &ssh.ClientConfig{
		User:            creds.Username,
		Auth:            authMethods,
		HostKeyCallback: hostKeyCB,
	}

	var d net.Dialer
	rawConn, err := d.DialContext(ctx, "tcp", addr)
	if err != nil {
		return sessionConn{}, fmt.Errorf("ssh_dial_failed: %w", err)
	}
	sc, err := sshHandshakeConn(ctx, rawConn, addr, sshCfg)
	if err != nil {
		return sessionConn{}, err
	}
	sc.hostKeySHA256 = presentedFingerprint
	return sc, nil
}

func sshHandshakeConn(ctx context.Context, rawConn net.Conn, addr string, sshCfg *ssh.ClientConfig) (sessionConn, error) {
	if deadline, ok := ctx.Deadline(); ok {
		if err := rawConn.SetDeadline(deadline); err != nil {
			_ = rawConn.Close()
			return sessionConn{}, fmt.Errorf("ssh_set_deadline_failed: %w", err)
		}
	}

	var stateMu sync.Mutex
	var closed bool
	var client *ssh.Client
	var sess *ssh.Session
	var stdin io.WriteCloser
	var closeErr error

	closeNow := func() error {
		stateMu.Lock()
		if closed {
			err := closeErr
			stateMu.Unlock()
			return err
		}
		closed = true
		c, s, in := client, sess, stdin
		stateMu.Unlock()

		if in != nil {
			_ = in.Close()
		}
		if s != nil {
			_ = s.Close()
		}
		var err error
		if c != nil {
			err = c.Close()
		}
		_ = rawConn.Close()

		stateMu.Lock()
		closeErr = err
		stateMu.Unlock()
		return err
	}

	stopCancel := context.AfterFunc(ctx, func() {
		_ = closeNow()
	})

	abort := func(baseCode, cancelCode string, err error) (sessionConn, error) {
		stopCancel()
		_ = closeNow()
		if errors.Is(err, errHostKeyMismatch) {
			return sessionConn{}, errHostKeyMismatch
		}
		if ctx.Err() != nil {
			return sessionConn{}, fmt.Errorf("%s: %w", cancelCode, ctx.Err())
		}
		return sessionConn{}, fmt.Errorf("%s: %w", baseCode, err)
	}

	c, chans, reqs, err := ssh.NewClientConn(rawConn, addr, sshCfg)
	if err != nil {
		return abort("ssh_handshake_failed", "ssh_handshake_cancelled", err)
	}
	cl := ssh.NewClient(c, chans, reqs)
	stateMu.Lock()
	alreadyClosed := closed
	client = cl
	stateMu.Unlock()
	if alreadyClosed {
		return abort("ssh_handshake_failed", "ssh_handshake_cancelled", context.Canceled)
	}

	s, err := cl.NewSession()
	if err != nil {
		return abort("ssh_session_failed", "ssh_session_cancelled", err)
	}
	stateMu.Lock()
	alreadyClosed = closed
	sess = s
	stateMu.Unlock()
	if alreadyClosed {
		return abort("ssh_session_failed", "ssh_session_cancelled", context.Canceled)
	}

	if err := s.RequestPty("vt100", 40, 200, ssh.TerminalModes{ssh.ECHO: 0}); err != nil {
		return abort("ssh_pty_failed", "ssh_pty_cancelled", err)
	}
	in, err := s.StdinPipe()
	if err != nil {
		return abort("ssh_stdin_failed", "ssh_stdin_cancelled", err)
	}
	stateMu.Lock()
	alreadyClosed = closed
	stdin = in
	stateMu.Unlock()
	if alreadyClosed {
		return abort("ssh_stdin_failed", "ssh_stdin_cancelled", context.Canceled)
	}

	stdout, err := s.StdoutPipe()
	if err != nil {
		return abort("ssh_stdout_failed", "ssh_stdout_cancelled", err)
	}
	if err := s.Shell(); err != nil {
		return abort("ssh_shell_failed", "ssh_shell_cancelled", err)
	}

	return sessionConn{
		ReadWriteCloser: &sshShellRW{
			stdin:      in,
			stdout:     stdout,
			stopCancel: stopCancel,
			closeFn:    closeNow,
		},
	}, nil
}

type sshShellRW struct {
	stdin      io.WriteCloser
	stdout     io.Reader
	stopCancel func() bool
	closeFn    func() error
}

func (s *sshShellRW) Read(p []byte) (int, error)  { return s.stdout.Read(p) }
func (s *sshShellRW) Write(p []byte) (int, error) { return s.stdin.Write(p) }
func (s *sshShellRW) Close() error {
	if s.stopCancel != nil {
		s.stopCancel()
	}
	if s.closeFn != nil {
		return s.closeFn()
	}
	return nil
}
