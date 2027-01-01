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
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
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
	errHostKeyMismatch           = errors.New("ssh_host_key_mismatch")
	errMissingRestoreBody        = errors.New("missing_restore_body")
	errMissingRestoreBodySHA256  = errors.New("missing_restore_body_sha256")
	errRestoreBodyTooLarge       = errors.New("restore_body_too_large")
	errRestoreBodySHA256Mismatch = errors.New("restore_body_sha256_mismatch")
	errMissingFSMJSON            = errors.New("missing_fsm_json")
	errCLIError                  = errors.New("cli_error")
	errReservedVariableName      = errors.New("reserved_variable_name")
)

const (
	operationBackup         = "backup"
	hostKeyPolicyKnownHosts = "known_hosts"
	hostKeyPolicyTOFU       = "trust_on_first_use"
	hostKeyPolicySkipVerify = "skip_verify"
)

type commandRequest struct {
	ReturnID           string                 `json:"return_id"`
	Operation          string                 `json:"operation"`
	DeviceUID          string                 `json:"device_uid"`
	Host               string                 `json:"host"`
	Port               int                    `json:"port"`
	Transport          string                 `json:"transport"`
	ConfigKind         string                 `json:"config_kind"`
	VendorSyntax       string                 `json:"vendor_syntax"`
	SSHHostKeyPolicy   string                 `json:"ssh_host_key_policy"`
	ExpectedHostKey    string                 `json:"expected_host_key"`
	Variables          map[string]string      `json:"variables"`
	FSMJSON            string                 `json:"fsm_json"`
	RestoreBodyGzipB64 string                 `json:"restore_body_gzip_b64"`
	RestoreBodySHA256  string                 `json:"restore_body_sha256"`
	TimeoutSeconds     int                    `json:"timeout_seconds"`
	ExpiresAtUnix      int64                  `json:"expires_at_unix,omitempty"`
	SealedSecrets      *sealedSecretsEnvelope `json:"sealed_secrets"`

	// Plaintext credential fields are rejected on wire payloads so secrets
	// never travel unencrypted through ADDON_RETURNS.
	Username        string            `json:"username"`
	Password        string            `json:"password"`
	PrivateKeyPEM   string            `json:"private_key_pem"`
	SecretVariables map[string]string `json:"secret_variables"`
}

type resolvedSecrets struct {
	Username        string
	Password        string
	PrivateKeyPEM   string
	SecretVariables map[string]string
}

type executionResult struct {
	ReturnID      string `json:"return_id"`
	Operation     string `json:"operation"`
	DeviceUID     string `json:"device_uid"`
	ConfigKind    string `json:"config_kind"`
	VendorSyntax  string `json:"vendor_syntax"`
	Status        string `json:"status"`
	Error         string `json:"error,omitempty"`
	HostKeySHA256 string `json:"host_key_sha256,omitempty"`
	Body          string `json:"body,omitempty"`
	TraceRedacted string `json:"trace_redacted,omitempty"`
}

type hostKeyVerifier func(policy, addr, expected, presented string) error

type sessionConn struct {
	io.ReadWriteCloser
	hostKeySHA256 string
}

type dialerFunc func(ctx context.Context, req commandRequest, creds resolvedSecrets, verify hostKeyVerifier) (sessionConn, error)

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

func validateOperation(op string) bool {
	switch op {
	case operationBackup, "diagnostic", "script", "rollback":
		return true
	default:
		return false
	}
}

func (req commandRequest) hasPlaintextSecrets() bool {
	return req.Password != "" || req.PrivateKeyPEM != "" || len(req.SecretVariables) > 0 || req.Username != ""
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
	if req.ReturnID != envelopeReturnID && envelopeReturnID != "" {
		return executionResult{
			ReturnID: envelopeReturnID,
			Status:   "failed",
			Error:    "return_id_mismatch",
		}
	}

	// Reject unsealed credential fields in wire payloads.
	if req.hasPlaintextSecrets() {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        "plaintext_secrets_rejected",
		}
	}

	if req.ExpiresAtUnix > 0 && time.Now().Unix() > req.ExpiresAtUnix {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        "command_expired",
		}
	}

	if err := validateNoReservedVariableNames(req.Variables); err != nil {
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

	if !validateOperation(req.Operation) {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        fmt.Sprintf("unsupported_operation: %s", req.Operation),
		}
	}

	if req.Transport == "" {
		req.Transport = "ssh"
	}
	if req.Transport != "ssh" {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        fmt.Sprintf("unsupported_transport: %s", req.Transport),
		}
	}
	if req.Port <= 0 {
		req.Port = 22
	}
	if req.ConfigKind == "" {
		req.ConfigKind = "running"
	}

	profile, err := lookupVendorProfile(req.VendorSyntax)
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

	if _, err := showCommandFor(req.VendorSyntax, profile, req.ConfigKind); err != nil {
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

	bundle, err := unsealSecretsWithKeys(cfg.candidateEnvelopeKeys(), req.ReturnID, req.SealedSecrets)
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
	if err := validateNoReservedVariableNames(bundle.SecretVariables); err != nil {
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
	creds := resolvedSecrets(bundle)

	timeoutSec := req.TimeoutSeconds
	if timeoutSec <= 0 {
		timeoutSec = cfg.DefaultTimeoutSeconds
	}
	ctx, cancel := context.WithTimeout(parent, time.Duration(timeoutSec)*time.Second)
	defer cancel()

	if req.Operation == "rollback" {
		return e.runLiteralRestore(ctx, req, profile, creds, verify)
	}

	// Pre-validate FSM before dialing so invalid definitions fail without opening SSH.
	prePrompts := sessionPromptsForOperation(req.Operation, req.VendorSyntax, profile, deriveSessionPrompts(req.VendorSyntax, profile, ""))
	if _, err := buildMachineWithPrompts(req, profile, prePrompts, creds, e.clock, timeoutSec); err != nil {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        redactAllSecrets(err.Error(), creds),
		}
	}

	conn, err := e.dial(ctx, req, creds, verify)
	if err != nil {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        redactAllSecrets(err.Error(), creds),
		}
	}
	stopClose := context.AfterFunc(ctx, func() {
		_ = conn.Close()
	})
	defer func() {
		stopClose()
		_ = conn.Close()
	}()

	sp, err := probeSessionPrompt(ctx, conn, req.VendorSyntax, profile)
	if err != nil {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         redactAllSecrets(err.Error(), creds),
			HostKeySHA256: conn.hostKeySHA256,
		}
	}

	activePrompts := sessionPromptsForOperation(req.Operation, req.VendorSyntax, profile, sp)
	machine, err := buildMachineWithPrompts(req, profile, activePrompts, creds, e.clock, timeoutSec)
	if err != nil {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         redactAllSecrets(err.Error(), creds),
			HostKeySHA256: conn.hostKeySHA256,
		}
	}

	capture := newSessionCapture(conn)
	buf := &chasm.Buffer{
		In:            capture,
		Out:           capture,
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
			Error:         redactAllSecrets(err.Error(), creds),
			HostKeySHA256: conn.hostKeySHA256,
			TraceRedacted: redactAllSecrets(machine.History.Buffer, creds),
		}
	}

	trace := redactAllSecrets(machine.History.Buffer, creds)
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
			Error:         redactAllSecrets(errMsg, creds),
			HostKeySHA256: conn.hostKeySHA256,
			TraceRedacted: trace,
		}
	}

	body, cliErr := extractOperationBody(req, profile, activePrompts, capture)
	if cliErr != "" {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         redactAllSecrets("cli_error: "+cliErr, creds),
			HostKeySHA256: conn.hostKeySHA256,
			TraceRedacted: trace,
		}
	}

	// Keep backup body 100% verbatim; redact collector creds and secret runtime
	// variables from diagnostic and script output bodies so echoed secrets never leak.
	if req.Operation != operationBackup {
		body = redactAllSecrets(body, creds)
	}

	return executionResult{
		ReturnID:      req.ReturnID,
		Operation:     req.Operation,
		DeviceUID:     req.DeviceUID,
		ConfigKind:    req.ConfigKind,
		VendorSyntax:  req.VendorSyntax,
		Status:        "succeeded",
		HostKeySHA256: conn.hostKeySHA256,
		Body:          body,
		TraceRedacted: trace,
	}
}

func (e *executor) runLiteralRestore(
	ctx context.Context,
	req commandRequest,
	profile vendorProfile,
	creds resolvedSecrets,
	verify hostKeyVerifier,
) executionResult {
	if err := validateRestoreSupport(req.VendorSyntax, profile); err != nil {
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

	body, err := decodeRestoreBody(req.RestoreBodyGzipB64, req.RestoreBodySHA256)
	if err != nil {
		return failedRestoreResult(req, "", err, "", creds)
	}

	vendorKey := strings.ToLower(strings.TrimSpace(req.VendorSyntax))
	if vendorKey == vendorJunos && isSetFormat(body) {
		return executionResult{
			ReturnID:     req.ReturnID,
			Operation:    req.Operation,
			DeviceUID:    req.DeviceUID,
			ConfigKind:   req.ConfigKind,
			VendorSyntax: req.VendorSyntax,
			Status:       "failed",
			Error:        "unsupported_restore_format: juniper_junos:set",
		}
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

	sp, err := probeSessionPrompt(ctx, conn, req.VendorSyntax, profile)
	if err != nil {
		return failedRestoreResult(req, conn.hostKeySHA256, err, "", creds)
	}

	promptRE, err := regexp.Compile(sp.opRegex)
	if err != nil {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         "invalid_prompt_regex",
			HostKeySHA256: conn.hostKeySHA256,
		}
	}
	cfgPromptRE, err := regexp.Compile(sp.cfgRegex)
	if err != nil {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         "invalid_config_prompt_regex",
			HostKeySHA256: conn.hostKeySHA256,
		}
	}
	postCommitPromptRE, err := regexp.Compile(mutationSessionPrompts(req.VendorSyntax, profile).opRegex)
	if err != nil {
		return executionResult{
			ReturnID:      req.ReturnID,
			Operation:     req.Operation,
			DeviceUID:     req.DeviceUID,
			ConfigKind:    req.ConfigKind,
			VendorSyntax:  req.VendorSyntax,
			Status:        "failed",
			Error:         "invalid_prompt_regex",
			HostKeySHA256: conn.hostKeySHA256,
		}
	}

	var traceBuf bytes.Buffer
	sendAndWait := func(cmd string, waitRE *regexp.Regexp) error {
		if _, err := io.WriteString(conn, cmd); err != nil {
			return err
		}
		out, err := readUntilRegex(ctx, conn, waitRE)
		traceBuf.WriteString(out)
		if err != nil {
			return err
		}
		if cliErr := detectCLIError(out, profile); cliErr != "" {
			return fmt.Errorf("%w: %s", errCLIError, cliErr)
		}
		return nil
	}

	if profile.DisablePage != "" {
		if err := sendAndWait(profile.DisablePage+"\n", promptRE); err != nil {
			return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
		}
	}

	switch vendorKey {
	case vendorJunos:
		if err := sendAndWait(profile.EnterConfig+"\n", cfgPromptRE); err != nil {
			return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
		}
		if _, err := io.WriteString(conn, "load override terminal\n"); err != nil {
			return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
		}
		if _, err := io.WriteString(conn, body); err != nil {
			return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
		}
		if !strings.HasSuffix(body, "\n") {
			if _, err := io.WriteString(conn, "\n"); err != nil {
				return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
			}
		}
		if err := sendAndWait("\x04", cfgPromptRE); err != nil {
			return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
		}
		for _, exitCmd := range profile.ExitConfig {
			if err := sendAndWait(exitCmd+"\n", postCommitPromptRE); err != nil {
				return failedRestoreResult(req, conn.hostKeySHA256, err, traceBuf.String(), creds)
			}
		}
	default:
		return failedRestoreResult(req, conn.hostKeySHA256, fmt.Errorf("%w: %s", errUnsupportedRestoreVendor, vendorKey), traceBuf.String(), creds)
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
	for _, line := range strings.Split(body, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		return strings.HasPrefix(trimmed, "set ")
	}
	return false
}

func readUntilRegex(ctx context.Context, r io.Reader, re *regexp.Regexp) (string, error) {
	var buf bytes.Buffer
	tmp := make([]byte, 4096)
	type readRes struct {
		data []byte
		err  error
	}
	for {
		ch := make(chan readRes, 1)
		go func() {
			n, err := r.Read(tmp)
			if n > 0 {
				cp := make([]byte, n)
				copy(cp, tmp[:n])
				ch <- readRes{data: cp, err: err}
			} else {
				ch <- readRes{err: err}
			}
		}()
		select {
		case <-ctx.Done():
			return buf.String(), ctx.Err()
		case res := <-ch:
			if len(res.data) > 0 {
				buf.Write(res.data)
				if re.Match(buf.Bytes()) {
					return buf.String(), nil
				}
			}
			if res.err != nil {
				return buf.String(), res.err
			}
		}
	}
}

func validateNoReservedVariableNames(vars map[string]string) error {
	for k := range vars {
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "username", "password", "privatekey":
			return fmt.Errorf("%w: %s", errReservedVariableName, k)
		}
	}
	return nil
}

func probeSessionPrompt(ctx context.Context, rw io.ReadWriter, vendorSyntax string, profile vendorProfile) (sessionPrompts, error) {
	lineRE, err := promptLineRegexForVendor(vendorSyntax, profile)
	if err != nil {
		return sessionPrompts{}, err
	}
	writeErrCh := make(chan error, 1)
	go func() {
		_, werr := io.WriteString(rw, "\n")
		writeErrCh <- werr
	}()

	var buf bytes.Buffer
	type readRes struct {
		data []byte
		err  error
	}
	readOnce := func() <-chan readRes {
		ch := make(chan readRes, 1)
		go func() {
			tmp := make([]byte, 4096)
			n, rerr := rw.Read(tmp)
			if n > 0 {
				ch <- readRes{data: tmp[:n], err: rerr}
			} else {
				ch <- readRes{err: rerr}
			}
		}()
		return ch
	}

	ch := readOnce()
	for {
		select {
		case <-ctx.Done():
			return sessionPrompts{}, ctx.Err()
		case werr := <-writeErrCh:
			writeErrCh = nil
			if werr != nil {
				return sessionPrompts{}, werr
			}
		case res := <-ch:
			if len(res.data) > 0 {
				buf.Write(res.data)
				if observed, ok := extractLastPromptLine(buf.String(), lineRE); ok {
					return deriveSessionPrompts(vendorSyntax, profile, observed), nil
				}
			}
			if res.err != nil {
				return sessionPrompts{}, res.err
			}
			ch = readOnce()
		}
	}
}

func extractLastPromptLine(text string, lineRE *regexp.Regexp) (string, bool) {
	trimmedRight := strings.TrimRight(text, "\r\n")
	if trimmedRight == "" {
		return "", false
	}
	lastNL := strings.LastIndexByte(trimmedRight, '\n')
	tail := trimmedRight
	if lastNL >= 0 {
		tail = trimmedRight[lastNL+1:]
	}
	tail = strings.TrimSpace(tail)
	if lineRE.MatchString(tail) {
		return tail, true
	}
	return "", false
}

func sessionPromptsForOperation(operation, vendorSyntax string, p vendorProfile, observed sessionPrompts) sessionPrompts {
	if operation == "script" {
		return mutationSessionPrompts(vendorSyntax, p)
	}
	return observed
}

func buildMachineWithPrompts(req commandRequest, p vendorProfile, sp sessionPrompts, creds resolvedSecrets, clock chasm.Clock, timeoutSeconds int) (*chasm.Machine, error) {
	fsmText := req.FSMJSON
	if strings.TrimSpace(fsmText) == "" {
		if req.Operation != operationBackup {
			return nil, errMissingFSMJSON
		}
		var err error
		fsmText, err = builtinVendorFSMWithPrompt(req.VendorSyntax, p, req.ConfigKind, sp.opRegex, timeoutSeconds)
		if err != nil {
			return nil, err
		}
	}

	pm := &pb.Machine{}
	if err := protojson.Unmarshal([]byte(fsmText), pm); err != nil {
		return nil, fmt.Errorf("invalid_chasm_fsm: %w", err)
	}
	for _, st := range pm.GetState() {
		for _, c := range st.GetCase() {
			if sp.opRegex != "" && c.GetRegexp() == p.PromptRegex {
				c.SetRegexp(sp.opRegex)
			} else if sp.cfgRegex != "" && c.GetRegexp() == p.ConfigPromptRegex {
				c.SetRegexp(sp.cfgRegex)
			}
		}
	}

	m := chasm.FromProto(pm)
	if m.Parameters.Variables == nil {
		m.Parameters.Variables = map[string]*chasm.Variable{}
	}

	for k, v := range req.Variables {
		m.Parameters.Variables[k] = &chasm.Variable{Name: k, Value: v, Secret: false}
	}

	// Mark ALL collector login credentials (including username) and secret: true
	// runtime script variables as Secret: true so Chasm redacts them from traces.
	if creds.Username != "" {
		m.Parameters.Variables["Username"] = &chasm.Variable{Name: "Username", Value: creds.Username, Secret: true}
	}
	if creds.Password != "" {
		m.Parameters.Variables["Password"] = &chasm.Variable{Name: "Password", Value: creds.Password, Secret: true}
	}
	if creds.PrivateKeyPEM != "" {
		m.Parameters.Variables["PrivateKey"] = &chasm.Variable{Name: "PrivateKey", Value: creds.PrivateKeyPEM, Secret: true}
	}
	for k, v := range creds.SecretVariables {
		m.Parameters.Variables[k] = &chasm.Variable{Name: k, Value: v, Secret: true}
	}

	m.Clock = clock
	if err := m.Build(); err != nil {
		return nil, fmt.Errorf("chasm_build_failed: %w", err)
	}
	return &m, nil
}

func redactAllSecrets(text string, creds resolvedSecrets) string {
	out := text
	if creds.Username != "" {
		out = strings.ReplaceAll(out, creds.Username, chasm.RedactionString)
	}
	if creds.Password != "" {
		out = strings.ReplaceAll(out, creds.Password, chasm.RedactionString)
	}
	if creds.PrivateKeyPEM != "" {
		out = strings.ReplaceAll(out, creds.PrivateKeyPEM, chasm.RedactionString)
	}
	for _, secretVal := range creds.SecretVariables {
		if secretVal != "" {
			out = strings.ReplaceAll(out, secretVal, chasm.RedactionString)
		}
	}
	return out
}

type commandSegment struct {
	sent     string
	received bytes.Buffer
}

type sessionCapture struct {
	rw       io.ReadWriter
	mu       sync.Mutex
	segments []*commandSegment
}

func newSessionCapture(rw io.ReadWriter) *sessionCapture {
	return &sessionCapture{
		rw:       rw,
		segments: []*commandSegment{{sent: ""}},
	}
}

func (sc *sessionCapture) Write(p []byte) (int, error) {
	sc.mu.Lock()
	sc.segments = append(sc.segments, &commandSegment{sent: string(p)})
	sc.mu.Unlock()
	return sc.rw.Write(p)
}

func (sc *sessionCapture) Read(p []byte) (int, error) {
	n, err := sc.rw.Read(p)
	if n > 0 {
		sc.mu.Lock()
		sc.segments[len(sc.segments)-1].received.Write(p[:n])
		sc.mu.Unlock()
	}
	return n, err
}

func (sc *sessionCapture) snapshot() []struct {
	sent string
	recv string
} {
	sc.mu.Lock()
	defer sc.mu.Unlock()
	out := make([]struct {
		sent string
		recv string
	}, len(sc.segments))
	for i, seg := range sc.segments {
		out[i].sent = seg.sent
		out[i].recv = seg.received.String()
	}
	return out
}

func extractOperationBody(req commandRequest, p vendorProfile, sp sessionPrompts, capture *sessionCapture) (string, string) {
	segs := capture.snapshot()
	opPattern := sp.opRegex
	if opPattern == "" {
		opPattern = p.PromptRegex
	}
	cfgPattern := sp.cfgRegex
	if cfgPattern == "" {
		cfgPattern = p.ConfigPromptRegex
	}
	promptRE, _ := regexp.Compile(opPattern)
	cfgPromptRE, _ := regexp.Compile(cfgPattern)

	if req.Operation == operationBackup {
		showCmd, err := showCommandFor(req.VendorSyntax, p, req.ConfigKind)
		if err != nil {
			return "", err.Error()
		}
		for i := len(segs) - 1; i >= 0; i-- {
			sentTrim := strings.TrimSpace(segs[i].sent)
			if sentTrim == showCmd {
				cleaned := cleanCommandOutput(segs[i].recv, sentTrim, promptRE)
				if cliErr := detectCLIError(cleaned, p); cliErr != "" {
					return "", cliErr
				}
				return cleaned, ""
			}
		}
		return "", "show_command_not_observed"
	}

	var combined strings.Builder
	for _, seg := range segs {
		sentTrim := strings.TrimSpace(seg.sent)
		if sentTrim == "" || sentTrim == p.DisablePage {
			continue
		}
		cleaned := cleanCommandOutput(seg.recv, sentTrim, promptRE)
		if cfgPromptRE != nil {
			cleaned = stripTrailingPromptLine(cleaned, cfgPromptRE)
		}
		if cliErr := detectCLIError(cleaned, p); cliErr != "" {
			return "", cliErr
		}
		combined.WriteString(cleaned)
	}
	return combined.String(), ""
}

func cleanCommandOutput(raw string, sentCmd string, promptRE *regexp.Regexp) string {
	out := raw

	// Surgically strip the echoed command line at the start without normalizing
	// line endings inside the captured configuration body.
	if sentCmd != "" {
		if idx := strings.IndexByte(out, '\n'); idx >= 0 {
			if strings.TrimSpace(out[:idx]) == sentCmd {
				out = out[idx+1:]
			}
		}
	}

	return stripTrailingPromptLine(out, promptRE)
}

func stripTrailingPromptLine(out string, promptRE *regexp.Regexp) string {
	if promptRE == nil || out == "" {
		return out
	}
	trimmedRight := strings.TrimRight(out, "\r\n")
	lastNL := strings.LastIndexByte(trimmedRight, '\n')
	if lastNL < 0 {
		if promptRE.MatchString(trimmedRight) {
			return ""
		}
		return out
	}
	tailLine := trimmedRight[lastNL+1:]
	if promptRE.MatchString(tailLine) {
		return trimmedRight[:lastNL+1]
	}
	return out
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
