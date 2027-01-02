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
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/google/chasm/go/chasm"
	pb "github.com/google/chasm/go/proto/chasm/v1"
	"google.golang.org/protobuf/encoding/protojson"
)

var (
	errMissingFSMJSON       = errors.New("missing_fsm_json")
	errReservedVariableName = errors.New("reserved_variable_name")
)

const (
	transportTelnet      = "telnet"
	configKindRunning    = "running"
	operationBackup      = "backup"
	maxTraceRawScanBytes = 64 * 1024
)

type commandRequest struct {
	SealedSecrets      *sealedSecretsEnvelope `json:"sealed_secrets"`
	Variables          map[string]string      `json:"variables"`
	SecretVariables    map[string]string      `json:"secret_variables"`
	GNMIOperations     []gnmiOperation        `json:"gnmi_operations,omitempty"`
	GNMIPaths          []string               `json:"gnmi_paths,omitempty"`
	GNMIScopePaths     []gnmiScopePathInput   `json:"gnmi_scope_paths,omitempty"`
	ReturnID           string                 `json:"return_id"`
	Operation          string                 `json:"operation"`
	DeviceUID          string                 `json:"device_uid"`
	Host               string                 `json:"host"`
	Transport          string                 `json:"transport"`
	ConfigKind         string                 `json:"config_kind"`
	VendorSyntax       string                 `json:"vendor_syntax"`
	SSHHostKeyPolicy   string                 `json:"ssh_host_key_policy"`
	ExpectedHostKey    string                 `json:"expected_host_key"`
	FSMJSON            string                 `json:"fsm_json"`
	RestoreBodyGzipB64 string                 `json:"restore_body_gzip_b64"`
	RestoreBodySHA256  string                 `json:"restore_body_sha256"`
	GNMIEncoding       string                 `json:"gnmi_encoding,omitempty"`
	GNMIOrigin         string                 `json:"gnmi_origin,omitempty"`
	GNMIDataType       string                 `json:"gnmi_data_type,omitempty"`
	GNMITLSMode        string                 `json:"gnmi_tls_mode,omitempty"`
	GNMIServerName     string                 `json:"gnmi_server_name,omitempty"`
	// Plaintext credential fields are rejected on wire payloads.
	Username                string `json:"username"`
	Password                string `json:"password"`
	PrivateKeyPEM           string `json:"private_key_pem"`
	EnablePassword          string `json:"enable_password"`
	ClientCertPEM           string `json:"client_cert_pem,omitempty"`
	ClientKeyPEM            string `json:"client_key_pem,omitempty"`
	CACertPEM               string `json:"ca_cert_pem,omitempty"`
	ExpiresAtUnix           int64  `json:"expires_at_unix,omitempty"`
	Port                    int    `json:"port"`
	TimeoutSeconds          int    `json:"timeout_seconds"`
	CaptureImplicitDefaults bool   `json:"capture_implicit_defaults,omitempty"`
}

type resolvedSecrets struct {
	SecretVariables map[string]string
	GNMIOperations  []gnmiOperation
	Username        string
	Password        string
	PrivateKeyPEM   string
	EnablePassword  string
	ClientCertPEM   string
	ClientKeyPEM    string
	CACertPEM       string
}

type executionResult struct {
	YANGModels               []yangModelInfo `json:"yang_models,omitempty"`
	SupportedEncodings       []string        `json:"supported_encodings,omitempty"`
	ScopePaths               []gnmiScopePath `json:"scope_paths,omitempty"`
	ReturnID                 string          `json:"return_id"`
	Operation                string          `json:"operation"`
	DeviceUID                string          `json:"device_uid"`
	ConfigKind               string          `json:"config_kind"`
	VendorSyntax             string          `json:"vendor_syntax"`
	Status                   string          `json:"status"`
	Error                    string          `json:"error,omitempty"`
	HostKeySHA256            string          `json:"host_key_sha256,omitempty"`
	Body                     string          `json:"body,omitempty"`
	TraceRedacted            string          `json:"trace_redacted,omitempty"`
	TransportUsed            string          `json:"transport_used,omitempty"`
	ConfigFormat             string          `json:"config_format,omitempty"`
	GNMIVersion              string          `json:"gnmi_version,omitempty"`
	CapabilitiesJSON         string          `json:"capabilities_json,omitempty"`
	IncludesImplicitDefaults bool            `json:"includes_implicit_defaults,omitempty"`
}

type executor struct {
	vendorProfiles func() map[string]vendorProfile
	dial           dialerFunc
	clock          chasm.Clock
}

func newExecutor(dial dialerFunc) *executor {
	if dial == nil {
		dial = defaultDial
	}
	return &executor{dial: dial, vendorProfiles: sync.OnceValue(loadVendorCatalog)}
}

func validateOperation(op string) bool {
	switch op {
	case operationBackup, "diagnostic", "script", "rollback",
		operationGNMICapabilities, operationGNMIGet, operationGNMISet:
		return true
	default:
		return false
	}
}

func (req commandRequest) hasPlaintextSecrets() bool {
	return req.Password != "" || req.PrivateKeyPEM != "" || req.EnablePassword != "" || len(req.SecretVariables) > 0 ||
		req.Username != "" || req.ClientCertPEM != "" || req.ClientKeyPEM != "" || req.CACertPEM != "" ||
		len(req.GNMIOperations) > 0
}

func failedExecutionResult(req commandRequest, errMsg, hostKey, trace string) executionResult {
	return executionResult{
		ReturnID:      req.ReturnID,
		Operation:     req.Operation,
		DeviceUID:     req.DeviceUID,
		ConfigKind:    req.ConfigKind,
		VendorSyntax:  req.VendorSyntax,
		Status:        "failed",
		Error:         errMsg,
		HostKeySHA256: hostKey,
		TraceRedacted: trace,
	}
}

func (req *commandRequest) validateAndSetDefaults() string {
	// Reject unsealed credential fields in wire payloads.
	if req.hasPlaintextSecrets() {
		return "plaintext_secrets_rejected"
	}

	if req.ExpiresAtUnix > 0 && time.Now().Unix() > req.ExpiresAtUnix {
		return "command_expired"
	}

	if err := validateNoReservedVariableNames(req.Variables); err != nil {
		return err.Error()
	}

	if !validateOperation(req.Operation) {
		return fmt.Sprintf("unsupported_operation: %s", req.Operation)
	}

	if isGNMIOperation(req.Operation) {
		return req.validateAndSetGNMIDefaults()
	}
	if req.Transport == "" {
		req.Transport = "ssh"
	}
	if req.Transport != "ssh" && req.Transport != transportTelnet {
		return fmt.Sprintf("unsupported_transport: %s", req.Transport)
	}
	if req.Port <= 0 {
		if req.Transport == transportTelnet {
			req.Port = 23
		} else {
			req.Port = 22
		}
	}
	if req.ConfigKind == "" {
		req.ConfigKind = configKindRunning
	}
	return ""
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

	if reason := req.validateAndSetDefaults(); reason != "" {
		return failedExecutionResult(req, reason, "", "")
	}

	if isGNMIOperation(req.Operation) {
		return e.runGNMIReturn(parent, req, cfg)
	}

	return e.runCLIReturn(parent, req, cfg, verify)
}

func (e *executor) runCLIReturn(parent context.Context, req commandRequest, cfg ncmConfig, verify hostKeyVerifier) executionResult {
	profile, err := e.lookupVendorProfile(req.VendorSyntax)
	if err != nil {
		return failedExecutionResult(req, err.Error(), "", "")
	}

	if _, _, err := showCommandForWithOptions(req.VendorSyntax, profile, req.ConfigKind, req.CaptureImplicitDefaults); err != nil {
		return failedExecutionResult(req, err.Error(), "", "")
	}

	bundle, err := unsealSecretsWithAEADs(cfg.envelopeAEADs, req.ReturnID, req.SealedSecrets)
	if err != nil {
		return failedExecutionResult(req, err.Error(), "", "")
	}
	if err := validateNoReservedVariableNames(bundle.SecretVariables); err != nil {
		return failedExecutionResult(req, err.Error(), "", "")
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

	// Pre-parse custom FSM once before dialing; built-in backups skip pre-dial
	// construction since vendor syntax and config kind are already validated.
	var parsedPM *pb.Machine
	if strings.TrimSpace(req.FSMJSON) != "" {
		parsedPM, err = parseFSMProto(req.FSMJSON)
		if err != nil {
			return failedExecutionResult(req, redactAllSecrets(err.Error(), creds), "", "")
		}
		prePrompts := sessionPromptsForOperation(req.Operation, req.VendorSyntax, profile, deriveSessionPrompts(req.VendorSyntax, profile, ""))
		if _, err := buildMachineFromProto(req, profile, parsedPM, prePrompts, creds, e.clock, false); err != nil {
			return failedExecutionResult(req, redactAllSecrets(err.Error(), creds), "", "")
		}
	} else if req.Operation != operationBackup {
		return failedExecutionResult(req, errMissingFSMJSON.Error(), "", "")
	}

	conn, err := e.dial(ctx, req, creds, verify)
	if err != nil {
		return failedExecutionResult(req, redactAllSecrets(err.Error(), creds), "", "")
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
	observedPrompt, sp, err := probeSessionPrompt(ctx, buf, req.VendorSyntax, profile, e.clock, timeoutSec)
	if err != nil {
		if capture.overflowed() {
			return failedExecutionResult(req, errResultTooLarge.Error(), conn.hostKeySHA256, "")
		}
		return failedExecutionResult(req, redactAllSecrets(err.Error(), creds), conn.hostKeySHA256, "")
	}
	capture.reset()

	if shouldEnterEnableMode(req.VendorSyntax, observedPrompt, creds) {
		sp, err = enterEnableMode(ctx, buf, req.VendorSyntax, profile, observedPrompt, creds, e.clock, timeoutSec)
		if err != nil {
			return failedExecutionResult(req, redactAllSecrets(err.Error(), creds), conn.hostKeySHA256, "")
		}
		capture.reset()
	}

	activePrompts := sessionPromptsForOperation(req.Operation, req.VendorSyntax, profile, sp)
	var machine *chasm.Machine
	var includesImplicitDefaults bool
	if parsedPM != nil {
		machine, err = buildMachineFromProto(req, profile, parsedPM, activePrompts, creds, e.clock, true)
	} else {
		machine, includesImplicitDefaults, err = buildBuiltinMachine(req, profile, activePrompts, creds, e.clock, timeoutSec)
	}
	if err != nil {
		return failedExecutionResult(req, redactAllSecrets(err.Error(), creds), conn.hostKeySHA256, "")
	}

	if err := machine.Start(ctx, buf); err != nil {
		if capture.overflowed() {
			return failedExecutionResult(req, errResultTooLarge.Error(), conn.hostKeySHA256, redactTrace(machine.History.Buffer, creds))
		}
		return failedExecutionResult(
			req,
			redactAllSecrets(err.Error(), creds),
			conn.hostKeySHA256,
			redactTrace(machine.History.Buffer, creds),
		)
	}

	if capture.overflowed() {
		return failedExecutionResult(req, errResultTooLarge.Error(), conn.hostKeySHA256, redactTrace(machine.History.Buffer, creds))
	}

	trace := redactTrace(machine.History.Buffer, creds)
	if machine.Result != chasm.ResultSuccess {
		errMsg := machine.ResultMessage
		if errMsg == "" {
			errMsg = machine.Result.String()
		}
		return failedExecutionResult(req, redactAllSecrets(errMsg, creds), conn.hostKeySHA256, trace)
	}

	body, cliErr := extractOperationBody(req, profile, activePrompts, capture, includesImplicitDefaults)
	if cliErr != "" {
		return failedExecutionResult(req, redactAllSecrets("cli_error: "+cliErr, creds), conn.hostKeySHA256, trace)
	}

	// Keep backup body 100% verbatim; redact collector creds and secret runtime
	// variables from diagnostic and script output bodies so echoed secrets never leak.
	if req.Operation != operationBackup {
		body = redactAllSecrets(body, creds)
	}

	return executionResult{
		ReturnID:                 req.ReturnID,
		Operation:                req.Operation,
		DeviceUID:                req.DeviceUID,
		ConfigKind:               req.ConfigKind,
		VendorSyntax:             req.VendorSyntax,
		Status:                   "succeeded",
		HostKeySHA256:            conn.hostKeySHA256,
		Body:                     body,
		TraceRedacted:            trace,
		TransportUsed:            req.Transport,
		ConfigFormat:             "cli_text",
		IncludesImplicitDefaults: includesImplicitDefaults,
	}
}

func validateNoReservedVariableNames(vars map[string]string) error {
	for k := range vars {
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "username", "password", "privatekey", "enablepassword":
			return fmt.Errorf("%w: %s", errReservedVariableName, k)
		}
	}
	return nil
}

func sessionPromptsForOperation(operation, vendorSyntax string, p vendorProfile, observed sessionPrompts) sessionPrompts {
	if operation == "script" {
		return mutationSessionPrompts(vendorSyntax, p)
	}
	return observed
}

func parseFSMProto(fsmText string) (*pb.Machine, error) {
	pm := &pb.Machine{}
	if err := protojson.Unmarshal([]byte(fsmText), pm); err != nil {
		return nil, fmt.Errorf("invalid_chasm_fsm: %w", err)
	}
	return pm, nil
}

func buildMachineFromProto(req commandRequest, p vendorProfile, pm *pb.Machine, sp sessionPrompts, creds resolvedSecrets, clock chasm.Clock, rewritePrompts bool) (*chasm.Machine, error) {
	if rewritePrompts {
		for _, st := range pm.GetState() {
			for _, c := range st.GetCase() {
				if sp.opRegex != "" && c.GetRegexp() == p.PromptRegex {
					c.SetRegexp(sp.opRegex)
				} else if sp.cfgRegex != "" && c.GetRegexp() == p.ConfigPromptRegex {
					c.SetRegexp(sp.cfgRegex)
				}
			}
		}
	}
	m := chasm.FromProto(pm)
	if m.Parameters.Variables == nil {
		m.Parameters.Variables = chasm.Variables{}
	}
	for k, v := range req.Variables {
		m.Parameters.Variables[k] = &chasm.Variable{Name: k, Value: v, Secret: false}
	}
	attachCredentialVars(m.Parameters.Variables, creds)
	m.Clock = clock
	if err := m.Build(); err != nil {
		return nil, fmt.Errorf("chasm_build_failed: %w", err)
	}
	return &m, nil
}

func buildBuiltinMachine(req commandRequest, p vendorProfile, sp sessionPrompts, creds resolvedSecrets, clock chasm.Clock, timeoutSeconds int) (*chasm.Machine, bool, error) {
	m, includesImplicitDefaults, err := buildBuiltinBackupMachine(req.VendorSyntax, p, req.ConfigKind, sp.opRegex, timeoutSeconds, req.CaptureImplicitDefaults)
	if err != nil {
		return nil, false, err
	}
	for k, v := range req.Variables {
		m.Parameters.Variables[k] = &chasm.Variable{Name: k, Value: v, Secret: false}
	}
	attachCredentialVars(m.Parameters.Variables, creds)
	m.Clock = clock
	if err := m.Build(); err != nil {
		return nil, false, fmt.Errorf("chasm_build_failed: %w", err)
	}
	return m, includesImplicitDefaults, nil
}

func attachCredentialVars(vars map[string]*chasm.Variable, creds resolvedSecrets) {
	// Mark ALL collector login credentials (including username and enable password)
	// and secret: true runtime script variables as Secret: true so Chasm redacts them from traces.
	if creds.Username != "" {
		vars["Username"] = &chasm.Variable{Name: "Username", Value: creds.Username, Secret: true}
	}
	if creds.Password != "" {
		vars["Password"] = &chasm.Variable{Name: "Password", Value: creds.Password, Secret: true}
	}
	if creds.PrivateKeyPEM != "" {
		vars["PrivateKey"] = &chasm.Variable{Name: "PrivateKey", Value: creds.PrivateKeyPEM, Secret: true}
	}
	if creds.EnablePassword != "" {
		vars["EnablePassword"] = &chasm.Variable{Name: "EnablePassword", Value: creds.EnablePassword, Secret: true}
	}
	for k, v := range creds.SecretVariables {
		vars[k] = &chasm.Variable{Name: k, Value: v, Secret: true}
	}
}
