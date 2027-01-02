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
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	telnetIAC  = 255
	telnetDONT = 254
	telnetDO   = 253
	telnetWONT = 252
	telnetWILL = 251
	telnetSB   = 250
	telnetSE   = 240
)

var (
	errTelnetAuthFailed   = errors.New("telnet_auth_failed")
	errTelnetMissingCreds = errors.New("telnet_missing_credentials")
	telnetUserPromptRE    = regexp.MustCompile(`(?i)(?:username|login)\s*:\s*$`)
	telnetPassPromptRE    = regexp.MustCompile(`(?i)password\s*:\s*$`)
	telnetAuthFailRE      = regexp.MustCompile(`(?i)(?:authentication failed|login incorrect|access denied|bad passwords|%\s*authorization failed)`)
	telnetShellPromptRE   = regexp.MustCompile(`(?m)[^\r\n]+[>#$]\s*$`)
)

func dialTelnet(ctx context.Context, req commandRequest, creds resolvedSecrets) (sessionConn, error) {
	if strings.TrimSpace(creds.Username) == "" && creds.Password == "" {
		return sessionConn{}, errTelnetMissingCreds
	}
	port := req.Port
	if port <= 0 {
		port = 23
	}
	addr := net.JoinHostPort(req.Host, strconv.Itoa(port))
	var d net.Dialer
	rawConn, err := d.DialContext(ctx, "tcp", addr)
	if err != nil {
		return sessionConn{}, fmt.Errorf("telnet_dial_failed: %w", err)
	}
	if deadline, ok := ctx.Deadline(); ok {
		if err := rawConn.SetDeadline(deadline); err != nil {
			_ = rawConn.Close()
			return sessionConn{}, fmt.Errorf("telnet_set_deadline_failed: %w", err)
		}
	}

	tc := newTelnetConn(ctx, rawConn)
	if err := tc.authenticate(ctx, creds); err != nil {
		_ = tc.Close()
		return sessionConn{}, err
	}
	return sessionConn{ReadWriteCloser: tc}, nil
}

type iacParserState uint8

const (
	iacStateNormal iacParserState = iota
	iacStateSeen
	iacStateCmdOption
	iacStateSubneg
	iacStateSubnegIAC
)

type telnetConn struct {
	raw        net.Conn
	stopCancel func() bool
	mu         sync.Mutex
	readBuf    []byte
	closed     bool
	iacState   iacParserState
	iacCmd     byte
}

func newTelnetConn(ctx context.Context, raw net.Conn) *telnetConn {
	tc := &telnetConn{raw: raw}
	tc.stopCancel = context.AfterFunc(ctx, func() {
		_ = tc.Close()
	})
	return tc
}

func (t *telnetConn) Read(p []byte) (int, error) {
	t.mu.Lock()
	if len(t.readBuf) > 0 {
		n := copy(p, t.readBuf)
		t.readBuf = t.readBuf[n:]
		t.mu.Unlock()
		return n, nil
	}
	t.mu.Unlock()

	tmp := make([]byte, max(len(p), 256))
	for {
		n, err := t.raw.Read(tmp)
		if n > 0 {
			clean := t.stripIAC(tmp[:n])
			if len(clean) > 0 {
				copied := copy(p, clean)
				if copied < len(clean) {
					t.mu.Lock()
					t.readBuf = append(t.readBuf, clean[copied:]...)
					t.mu.Unlock()
				}
				return copied, err
			}
		}
		if err != nil {
			return 0, err
		}
	}
}

func (t *telnetConn) Write(p []byte) (int, error) {
	if bytes.IndexByte(p, telnetIAC) < 0 {
		return t.raw.Write(p)
	}
	escaped := make([]byte, 0, len(p)+8)
	for _, b := range p {
		escaped = append(escaped, b)
		if b == telnetIAC {
			escaped = append(escaped, telnetIAC)
		}
	}
	if _, err := t.raw.Write(escaped); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (t *telnetConn) Close() error {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return nil
	}
	t.closed = true
	t.mu.Unlock()
	if t.stopCancel != nil {
		t.stopCancel()
	}
	return t.raw.Close()
}

func (t *telnetConn) stripIAC(in []byte) []byte {
	out := make([]byte, 0, len(in))
	var reply []byte
	for _, b := range in {
		switch t.iacState {
		case iacStateNormal:
			if b == telnetIAC {
				t.iacState = iacStateSeen
			} else {
				out = append(out, b)
			}
		case iacStateSeen:
			switch b {
			case telnetIAC:
				out = append(out, telnetIAC)
				t.iacState = iacStateNormal
			case telnetDO, telnetWILL, telnetDONT, telnetWONT:
				t.iacCmd = b
				t.iacState = iacStateCmdOption
			case telnetSB:
				t.iacState = iacStateSubneg
			default:
				t.iacState = iacStateNormal
			}
		case iacStateCmdOption:
			switch t.iacCmd {
			case telnetDO:
				reply = append(reply, telnetIAC, telnetWONT, b)
			case telnetWILL:
				reply = append(reply, telnetIAC, telnetDONT, b)
			}
			t.iacState = iacStateNormal
		case iacStateSubneg:
			if b == telnetIAC {
				t.iacState = iacStateSubnegIAC
			}
		case iacStateSubnegIAC:
			if b == telnetSE {
				t.iacState = iacStateNormal
			} else if b != telnetIAC {
				t.iacState = iacStateSubneg
			}
		}
	}
	if len(reply) > 0 {
		_, _ = t.raw.Write(reply)
	}
	return out
}

func (t *telnetConn) authenticate(ctx context.Context, creds resolvedSecrets) error {
	var acc bytes.Buffer
	buf := make([]byte, 1024)
	sentUser := false
	sentPass := false

	for {
		if ctx.Err() != nil {
			return fmt.Errorf("telnet_auth_cancelled: %w", ctx.Err())
		}
		_ = t.raw.SetReadDeadline(time.Now().Add(5 * time.Second))
		n, err := t.Read(buf)
		if n > 0 {
			acc.Write(buf[:n])
			text := acc.String()
			if telnetAuthFailRE.MatchString(text) {
				return errTelnetAuthFailed
			}
			switch {
			case !sentUser && creds.Username != "" && telnetUserPromptRE.MatchString(text):
				if _, wErr := io.WriteString(t, creds.Username+"\r\n"); wErr != nil {
					return fmt.Errorf("telnet_write_username_failed: %w", wErr)
				}
				sentUser = true
				acc.Reset()
			case !sentPass && creds.Password != "" && telnetPassPromptRE.MatchString(text):
				if _, wErr := io.WriteString(t, creds.Password+"\r\n"); wErr != nil {
					return fmt.Errorf("telnet_write_password_failed: %w", wErr)
				}
				sentPass = true
				acc.Reset()
			case telnetShellPromptRE.MatchString(text):
				if deadline, ok := ctx.Deadline(); ok {
					_ = t.raw.SetReadDeadline(deadline)
				} else {
					_ = t.raw.SetReadDeadline(time.Time{})
				}
				t.mu.Lock()
				t.readBuf = append(append([]byte(nil), acc.Bytes()...), t.readBuf...)
				t.mu.Unlock()
				return nil
			}
		}
		if err != nil {
			var ne net.Error
			if errors.As(err, &ne) && ne.Timeout() {
				if sentUser || sentPass {
					return errTelnetAuthFailed
				}
				if _, wErr := io.WriteString(t, "\r\n"); wErr != nil {
					return fmt.Errorf("telnet_prompt_probe_failed: %w", wErr)
				}
				continue
			}
			return fmt.Errorf("telnet_auth_read_failed: %w", err)
		}
	}
}
