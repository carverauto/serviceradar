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
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/chasm/go/chasm"
	"golang.org/x/crypto/ssh"
)

var (
	errHostKeyMismatch  = errors.New("ssh_host_key_mismatch")
	errEnableAuthFailed = errors.New("enable_auth_failed")
	errPromptNotFound   = errors.New("session_prompt_not_observed")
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
		BufferSize:    64 * 1024,
		ChunkSize:     8 * 1024,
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
) (string, sessionPrompts, error) {
	captureRE := promptCaptureRegexForVendor(vendorSyntax, profile)
	if timeoutSeconds <= 0 {
		timeoutSeconds = 15
	}
	stateTimeout := time.Duration(timeoutSeconds) * time.Second
	cases := make([]*chasm.Case, 0, 2)
	if profile.ErrorRegex != "" {
		cases = append(cases, &chasm.Case{
			Regexp:           profile.ErrorRegex,
			SetResult:        chasm.ResultFailure,
			SetResultMessage: "device reported CLI error during prompt probe",
			Goto:             "End",
		})
	}
	cases = append(cases, &chasm.Case{
		Regexp:           captureRE,
		SetResult:        chasm.ResultSuccess,
		SetResultMessage: "prompt captured",
		Goto:             "End",
	})
	m := &chasm.Machine{
		Name:        "probe-session-prompt",
		Description: "Native Chasm prompt-capture FSM",
		Parameters: chasm.Parameters{
			DefaultTimeout: stateTimeout,
			GlobalTimeout:  stateTimeout + time.Second,
			Variables: chasm.Variables{
				"ObservedPrompt": {Name: "ObservedPrompt", Value: "", Secret: false},
			},
		},
		States: []*chasm.State{
			{
				Name:        "Start",
				SendInitial: "\n",
				CaseMode:    chasm.CaseModeAny,
				Cases:       cases,
			},
		},
		Clock: clock,
	}
	if err := m.Build(); err != nil {
		return "", sessionPrompts{}, fmt.Errorf("prompt_probe_build_failed: %w", err)
	}
	if err := m.Start(ctx, buf); err != nil {
		return "", sessionPrompts{}, err
	}
	if m.Result != chasm.ResultSuccess {
		if m.ResultMessage != "" {
			return "", sessionPrompts{}, fmt.Errorf("%w: %s", errPromptNotFound, m.ResultMessage)
		}
		return "", sessionPrompts{}, fmt.Errorf("%w: %s", errPromptNotFound, m.Result.String())
	}
	var observed string
	if m.Runtime != nil {
		if v := m.Runtime.V["ObservedPrompt"]; v != nil {
			observed = strings.TrimSpace(v.Value)
		}
	}
	if observed == "" {
		return "", sessionPrompts{}, errPromptNotFound
	}
	return observed, deriveSessionPrompts(vendorSyntax, profile, observed), nil
}

func shouldEnterEnableMode(vendorSyntax, observedPrompt string, creds resolvedSecrets) bool {
	if creds.EnablePassword == "" || !strings.HasSuffix(observedPrompt, ">") {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(vendorSyntax)) {
	case "cisco_ios", "cisco_nxos", "cisco_iosxr", "arista_eos":
		return true
	default:
		return false
	}
}

func enterEnableMode(
	ctx context.Context,
	buf *chasm.Buffer,
	vendorSyntax string,
	profile vendorProfile,
	observedPrompt string,
	creds resolvedSecrets,
	clock chasm.Clock,
	timeoutSeconds int,
) (sessionPrompts, error) {
	prefix := strings.TrimRight(strings.TrimSpace(observedPrompt), ">#")
	if prefix == "" {
		return deriveSessionPrompts(vendorSyntax, profile, observedPrompt), nil
	}
	q := regexp.QuoteMeta(prefix)
	userRE := `(?m)^` + q + `>\s*$`
	privRE := `(?m)^` + q + `#\s*$`
	if timeoutSeconds <= 0 {
		timeoutSeconds = 15
	}
	stateTimeout := time.Duration(timeoutSeconds) * time.Second
	vars := chasm.Variables{}
	attachCredentialVars(vars, creds)
	m := &chasm.Machine{
		Name:        "enter-enable-mode",
		Description: "Native Chasm enable-mode elevation FSM",
		Parameters: chasm.Parameters{
			DefaultTimeout: stateTimeout,
			GlobalTimeout:  stateTimeout + time.Second,
			Variables:      vars,
		},
		States: []*chasm.State{
			{
				Name:        "Start",
				SendInitial: "\n",
				CaseMode:    chasm.CaseModeAny,
				Cases: []*chasm.Case{
					{
						Regexp:           profile.ErrorRegex,
						SetResult:        chasm.ResultFailure,
						SetResultMessage: "device reported CLI error before enable",
						Goto:             "End",
					},
					{Regexp: userRE, Send: "enable\n", Goto: "SendEnablePassword"},
				},
			},
			{
				Name:     "SendEnablePassword",
				CaseMode: chasm.CaseModeAny,
				Cases: []*chasm.Case{
					{
						Regexp:           profile.ErrorRegex,
						SetResult:        chasm.ResultFailure,
						SetResultMessage: "device rejected enable command",
						Goto:             "End",
					},
					{
						Regexp:           privRE,
						SetResult:        chasm.ResultSuccess,
						SetResultMessage: "enable mode entered",
						Goto:             "End",
					},
					{
						Regexp: `(?i)password:\s*$`,
						Send:   "{{{V.EnablePassword.Value}}}\n",
						Goto:   "VerifyEnable",
					},
				},
			},
			{
				Name:     "VerifyEnable",
				CaseMode: chasm.CaseModeAny,
				Cases: []*chasm.Case{
					{
						Regexp:           `(?im)(?:password:\s*$|%\s*bad\s+secrets|%\s*access\s+denied)`,
						SetResult:        chasm.ResultFailure,
						SetResultMessage: "invalid enable password",
						Goto:             "End",
					},
					{
						Regexp:           profile.ErrorRegex,
						SetResult:        chasm.ResultFailure,
						SetResultMessage: "device reported CLI error during enable",
						Goto:             "End",
					},
					{
						Regexp:           privRE,
						SetResult:        chasm.ResultSuccess,
						SetResultMessage: "enable mode entered",
						Goto:             "End",
					},
				},
			},
		},
		Clock: clock,
	}
	if err := m.Build(); err != nil {
		return sessionPrompts{}, fmt.Errorf("enable_fsm_build_failed: %w", err)
	}
	if err := m.Start(ctx, buf); err != nil {
		return sessionPrompts{}, err
	}
	if m.Result != chasm.ResultSuccess {
		msg := m.ResultMessage
		if msg == "" {
			msg = m.Result.String()
		}
		return sessionPrompts{}, fmt.Errorf("%w: %s", errEnableAuthFailed, msg)
	}
	return deriveSessionPrompts(vendorSyntax, profile, prefix+"#"), nil
}

func isSSHAuthError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "unable to authenticate") ||
		strings.Contains(msg, "no supported methods remain")
}

func defaultDial(ctx context.Context, req commandRequest, creds resolvedSecrets, verify hostKeyVerifier) (sessionConn, error) {
	if req.Transport == transportTelnet {
		return dialTelnet(ctx, req, creds)
	}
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
		// SetDeadline uses the context deadline, but the socket timer can fire first.
		if errors.Is(err, os.ErrDeadlineExceeded) {
			return sessionConn{}, fmt.Errorf("%s: %w", cancelCode, context.DeadlineExceeded)
		}
		return sessionConn{}, fmt.Errorf("%s: %w", baseCode, err)
	}

	c, chans, reqs, err := ssh.NewClientConn(rawConn, addr, sshCfg)
	if err != nil {
		if isSSHAuthError(err) {
			return abort("ssh_auth_failed", "ssh_handshake_cancelled", err)
		}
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
