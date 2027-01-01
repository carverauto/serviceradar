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
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/google/chasm/go/chasm"
)

var (
	errMissingRestoreBody        = errors.New("missing_restore_body")
	errMissingRestoreBodySHA256  = errors.New("missing_restore_body_sha256")
	errRestoreBodyTooLarge       = errors.New("restore_body_too_large")
	errRestoreBodySHA256Mismatch = errors.New("restore_body_sha256_mismatch")
)

func (e *executor) runLiteralRestore(
	ctx context.Context,
	req commandRequest,
	profile vendorProfile,
	creds resolvedSecrets,
	verify hostKeyVerifier,
) executionResult {
	if err := validateRestoreSupport(req.VendorSyntax, profile); err != nil {
		return failedExecutionResult(req, err.Error(), "", "")
	}

	body, err := decodeRestoreBody(req.RestoreBodyGzipB64, req.RestoreBodySHA256)
	if err != nil {
		return failedRestoreResult(req, "", err, "", creds)
	}

	vendorKey := strings.ToLower(strings.TrimSpace(req.VendorSyntax))
	if vendorKey == vendorJunos && isSetFormat(body) {
		return failedExecutionResult(req, "unsupported_restore_format: juniper_junos:set", "", "")
	}
	if vendorKey != vendorJunos {
		return failedExecutionResult(req, fmt.Errorf("%w: %s", errUnsupportedRestoreVendor, vendorKey).Error(), "", "")
	}

	conn, err := e.dial(ctx, req, creds, verify)
	if err != nil {
		return failedRestoreResult(req, "", err, "", creds)
	}
	stopClose := context.AfterFunc(ctx, func() {
		_ = conn.Close()
	})
	defer func() {
		stopClose()
		_ = conn.Close()
	}()

	capture := newSessionCapture(conn)
	buf := newSessionBuffer(ctx, capture, e.clock)
	sp, err := probeSessionPrompt(ctx, buf, req.VendorSyntax, profile, e.clock, req.TimeoutSeconds)
	if err != nil {
		return failedRestoreResult(req, conn.hostKeySHA256, err, "", creds)
	}
	capture.reset()

	postCommitPrompts := mutationSessionPrompts(req.VendorSyntax, profile)
	machine, err := buildJunosOverrideMachine(profile, sp, postCommitPrompts, body, creds, e.clock, req.TimeoutSeconds)
	if err != nil {
		return failedRestoreResult(req, conn.hostKeySHA256, err, "", creds)
	}

	if err := machine.Start(ctx, buf); err != nil {
		if capture.overflowed() {
			return failedRestoreResult(req, conn.hostKeySHA256, errResultTooLarge, machine.History.Buffer, creds)
		}
		return failedRestoreResult(req, conn.hostKeySHA256, err, machine.History.Buffer, creds)
	}

	trace := redactTrace(machine.History.Buffer, creds)
	if machine.Result != chasm.ResultSuccess {
		errMsg := machine.ResultMessage
		if errMsg == "" {
			errMsg = machine.Result.String()
		}
		return failedExecutionResult(req, redactAllSecrets(errMsg, creds), conn.hostKeySHA256, trace)
	}

	return executionResult{
		ReturnID:      req.ReturnID,
		Operation:     req.Operation,
		DeviceUID:     req.DeviceUID,
		ConfigKind:    req.ConfigKind,
		VendorSyntax:  req.VendorSyntax,
		Status:        "succeeded",
		HostKeySHA256: conn.hostKeySHA256,
		TraceRedacted: redactAllSecrets("literal restore completed", creds),
	}
}

func buildJunosOverrideMachine(
	profile vendorProfile,
	sp sessionPrompts,
	postCommitPrompts sessionPrompts,
	body string,
	creds resolvedSecrets,
	clock chasm.Clock,
	timeoutSeconds int,
) (*chasm.Machine, error) {
	defaultMs, globalMs := normalizeTimeoutsMs(timeoutSeconds)

	// Ensure a newline terminates the override payload before Ctrl-D (0x04)
	// without modifying any line endings inside the verbatim body itself.
	overridePayload := body
	if !strings.HasSuffix(overridePayload, "\n") {
		overridePayload += "\n"
	}

	errCase := func(msg string) *chasm.Case {
		return &chasm.Case{
			Regexp:           profile.ErrorRegex,
			SetResult:        chasm.ResultFailure,
			SetResultMessage: msg,
			Goto:             "End",
		}
	}

	states := make([]*chasm.State, 0, 6)
	if profile.DisablePage != "" {
		states = append(states,
			&chasm.State{
				Name:        "Start",
				SendInitial: "\n",
				CaseMode:    chasm.CaseModeAny,
				Cases: []*chasm.Case{
					errCase("device reported CLI error during restore"),
					{Regexp: sp.opRegex, Send: profile.DisablePage + "\n", Goto: "EnterConfig"},
				},
			},
			&chasm.State{
				Name:     "EnterConfig",
				CaseMode: chasm.CaseModeAny,
				Cases: []*chasm.Case{
					errCase("device reported CLI error before configure"),
					{Regexp: sp.opRegex, Send: profile.EnterConfig + "\n", Goto: "LoadOverride"},
				},
			},
		)
	} else {
		states = append(states, &chasm.State{
			Name:        "Start",
			SendInitial: "\n",
			CaseMode:    chasm.CaseModeAny,
			Cases: []*chasm.Case{
				errCase("device reported CLI error before configure"),
				{Regexp: sp.opRegex, Send: profile.EnterConfig + "\n", Goto: "LoadOverride"},
			},
		})
	}

	exitCmds := profile.ExitConfig
	if len(exitCmds) == 0 {
		exitCmds = []string{"commit and-quit"}
	}

	states = append(states,
		&chasm.State{
			Name:     "LoadOverride",
			CaseMode: chasm.CaseModeAny,
			Cases: []*chasm.Case{
				errCase("device reported CLI error entering configuration mode"),
				{
					Regexp: sp.cfgRegex,
					Send:   "load override terminal\n{{{V.RestoreBody.Value}}}\x04",
					Goto:   "WaitLoaded",
				},
			},
		},
		&chasm.State{
			Name:     "WaitLoaded",
			CaseMode: chasm.CaseModeAny,
			Cases: []*chasm.Case{
				errCase("device reported CLI error during load override"),
				{Regexp: sp.cfgRegex, Send: exitCmds[0] + "\n", Goto: "Commit"},
			},
		},
	)

	states = append(states, buildCommitStates(exitCmds, postCommitPrompts.opRegex, errCase)...)

	// Mark RestoreBody Secret: true so config secrets never enter Chasm History.Buffer.
	vars := chasm.Variables{
		"RestoreBody": {
			Name:   "RestoreBody",
			Value:  overridePayload,
			Secret: true,
		},
	}
	attachCredentialVars(vars, creds)

	m := &chasm.Machine{
		Name:        "juniper-junos-inline-override",
		Description: "Native Chasm Junos load override terminal restore FSM",
		Parameters: chasm.Parameters{
			DefaultTimeout: time.Duration(defaultMs) * time.Millisecond,
			GlobalTimeout:  time.Duration(globalMs) * time.Millisecond,
			Variables:      vars,
		},
		States: states,
		Clock:  clock,
	}
	if err := m.Build(); err != nil {
		return nil, fmt.Errorf("restore_fsm_build_failed: %w", err)
	}
	return m, nil
}

func buildCommitStates(exitCmds []string, opRegex string, errCase func(string) *chasm.Case) []*chasm.State {
	commitSuccess := &chasm.Case{
		Regexp:           opRegex,
		SetResult:        chasm.ResultSuccess,
		SetResultMessage: "literal restore completed",
		Goto:             "End",
	}
	if len(exitCmds) == 1 {
		return []*chasm.State{
			{
				Name:     "Commit",
				CaseMode: chasm.CaseModeAny,
				Cases:    []*chasm.Case{errCase("device reported CLI error during commit"), commitSuccess},
			},
		}
	}
	out := make([]*chasm.State, 0, len(exitCmds))
	for i := 1; i < len(exitCmds); i++ {
		nextName := fmt.Sprintf("Commit%d", i+1)
		if i == len(exitCmds)-1 {
			nextName = "CommitDone"
		}
		curName := "Commit"
		if i > 1 {
			curName = fmt.Sprintf("Commit%d", i)
		}
		out = append(out, &chasm.State{
			Name:     curName,
			CaseMode: chasm.CaseModeAny,
			Cases: []*chasm.Case{
				errCase("device reported CLI error during commit"),
				{Regexp: opRegex, Send: exitCmds[i] + "\n", Goto: nextName},
			},
		})
	}
	out = append(out, &chasm.State{
		Name:     "CommitDone",
		CaseMode: chasm.CaseModeAny,
		Cases:    []*chasm.Case{errCase("device reported CLI error during commit"), commitSuccess},
	})
	return out
}

func failedRestoreResult(req commandRequest, hostKey string, err error, trace string, creds resolvedSecrets) executionResult {
	return executionResult{
		ReturnID:      req.ReturnID,
		Operation:     req.Operation,
		DeviceUID:     req.DeviceUID,
		ConfigKind:    req.ConfigKind,
		VendorSyntax:  req.VendorSyntax,
		Status:        "failed",
		Error:         redactAllSecrets(err.Error(), creds),
		HostKeySHA256: hostKey,
		TraceRedacted: redactAllSecrets(trace, creds),
	}
}

func decodeRestoreBody(gzipB64, expectedSHA string) (string, error) {
	if strings.TrimSpace(gzipB64) == "" {
		return "", errMissingRestoreBody
	}
	if len(expectedSHA) != 64 {
		return "", errMissingRestoreBodySHA256
	}
	compressed, err := base64.StdEncoding.DecodeString(gzipB64)
	if err != nil {
		return "", fmt.Errorf("invalid_restore_body_b64: %w", err)
	}
	gr, err := gzip.NewReader(bytes.NewReader(compressed))
	if err != nil {
		return "", fmt.Errorf("invalid_restore_body_gzip: %w", err)
	}

	const maxRestoreBytes = 4 * 1024 * 1024
	raw, err := io.ReadAll(io.LimitReader(gr, maxRestoreBytes+1))
	if closeErr := gr.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return "", fmt.Errorf("restore_body_gunzip_failed: %w", err)
	}
	if len(raw) > maxRestoreBytes {
		return "", errRestoreBodyTooLarge
	}
	sum := sha256.Sum256(raw)
	actual := hex.EncodeToString(sum[:])
	if !strings.EqualFold(actual, expectedSHA) {
		return "", errRestoreBodySHA256Mismatch
	}
	return string(raw), nil
}

func isSetFormat(body string) bool {
	rest := body
	for {
		line, after, hasNL := strings.Cut(rest, "\n")
		trimmed := strings.TrimSpace(line)
		if trimmed != "" && !strings.HasPrefix(trimmed, "#") {
			return strings.HasPrefix(trimmed, "set ")
		}
		if !hasNL {
			return false
		}
		rest = after
	}
}
