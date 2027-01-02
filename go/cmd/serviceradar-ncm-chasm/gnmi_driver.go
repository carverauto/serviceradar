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
	"cmp"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/openconfig/gnmi/proto/gnmi"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

const (
	gnmiOpDelete              = "delete"
	operationGNMICapabilities = "gnmi_capabilities"
	operationGNMIGet          = "gnmi_get"
	operationGNMISet          = "gnmi_set"
	transportGNMI             = "gnmi"
	defaultGNMIPort           = 9339
	defaultGNMIEncoding       = "json_ietf"
	defaultGNMIDataType       = "CONFIG"
	defaultGNMITLSMode        = "mtls"
	maxGNMIResponseBytes      = 64 * 1024 * 1024
)

var (
	errInvalidGNMIPath   = errors.New("invalid_gnmi_path")
	errInvalidGNMITLS    = errors.New("invalid_gnmi_tls")
	errInvalidGNMIEnc    = errors.New("unsupported_gnmi_encoding")
	errInvalidGNMIType   = errors.New("unsupported_gnmi_data_type")
	errInvalidGNMIOp     = errors.New("invalid_gnmi_operation")
	errInvalidGNMIValue  = errors.New("invalid_gnmi_value")
	errMissingGNMIHost   = errors.New("missing_gnmi_host")
	errMissingGNMIPaths  = errors.New("missing_gnmi_paths")
	errMissingGNMIOps    = errors.New("missing_gnmi_operations")
	errMissingClientCert = errors.New("missing_gnmi_client_cert")
	errInvalidCACertPEM  = errors.New("invalid_gnmi_ca_cert_pem")
	errInvalidControlChr = errors.New("gnmi_control_char_rejected")
)

type gnmiOperation struct {
	ValueJSON json.RawMessage `json:"value_json,omitempty"`
	Origin    *string         `json:"origin,omitempty"`
	Op        string          `json:"op"`
	Path      string          `json:"path"`
	Encoding  string          `json:"encoding,omitempty"`
}

type yangModelInfo struct {
	Name         string `json:"name"`
	Organization string `json:"organization,omitempty"`
	Version      string `json:"version,omitempty"`
}

type gnmiCapabilitiesPayload struct {
	SupportedModels    []yangModelInfo `json:"supported_models"`
	SupportedEncodings []string        `json:"supported_encodings"`
	GNMIVersion        string          `json:"gnmi_version"`
	ReadVerified       bool            `json:"read_verified"`
	VerifiedPaths      []string        `json:"verified_paths,omitempty"`
	ReadVerifyError    string          `json:"read_verify_error,omitempty"`
}

type gnmiSetSummary struct {
	Responses []gnmiSetResultItem `json:"responses"`
	Timestamp int64               `json:"timestamp,omitempty"`
}

type gnmiSetResultItem struct {
	Op   string `json:"op"`
	Path string `json:"path"`
}

func isGNMIOperation(op string) bool {
	return op == operationGNMICapabilities || op == operationGNMIGet || op == operationGNMISet
}

func normalizeGNMITLSMode(raw string) (string, error) {
	norm := strings.ToLower(strings.TrimSpace(raw))
	if norm == "" {
		norm = defaultGNMITLSMode
	}
	switch norm {
	case "mtls", "tls":
		return norm, nil
	default:
		return "", fmt.Errorf("%w: unsupported mode %s", errInvalidGNMITLS, raw)
	}
}

func (req *commandRequest) validateAndSetGNMIDefaults() string {
	if req.Transport == "" {
		req.Transport = transportGNMI
	}
	if req.Transport != transportGNMI {
		return fmt.Sprintf("unsupported_transport: %s", req.Transport)
	}
	if req.Port <= 0 {
		req.Port = defaultGNMIPort
	}
	if req.ConfigKind == "" {
		req.ConfigKind = configKindRunning
	}
	if strings.TrimSpace(req.Host) == "" {
		return errMissingGNMIHost.Error()
	}
	if hasUnsafeControlChars(req.Host) || hasUnsafeControlChars(req.GNMIOrigin) || hasUnsafeControlChars(req.GNMIServerName) {
		return errInvalidControlChr.Error()
	}
	var err error
	if _, req.GNMIEncoding, err = parseGNMIEncoding(req.GNMIEncoding); err != nil {
		return err.Error()
	}
	if _, req.GNMIDataType, err = parseGNMIDataType(req.GNMIDataType); err != nil {
		return err.Error()
	}
	if req.GNMITLSMode, err = normalizeGNMITLSMode(req.GNMITLSMode); err != nil {
		return err.Error()
	}
	switch req.Operation {
	case operationGNMIGet:
		if len(req.GNMIPaths) == 0 && len(req.GNMIScopePaths) == 0 {
			return errMissingGNMIPaths.Error()
		}
		for _, p := range req.GNMIPaths {
			if _, err := parseGNMIPath(req.GNMIOrigin, p); err != nil {
				return err.Error()
			}
		}
		for _, sp := range req.GNMIScopePaths {
			origin := resolveOrigin(sp.Origin, req.GNMIOrigin)
			if hasUnsafeControlChars(origin) {
				return errInvalidControlChr.Error()
			}
			if _, err := parseGNMIPath(origin, sp.Path); err != nil {
				return err.Error()
			}
		}
	case operationGNMISet:
		if req.GNMIEncoding != defaultGNMIEncoding {
			return fmt.Errorf("%w: %s", errInvalidGNMIEnc, req.GNMIEncoding).Error()
		}
	}
	return ""
}

func validateGNMIOperation(op *gnmiOperation, defaultOrigin, defaultEnc string) error {
	op.Op = strings.ToLower(strings.TrimSpace(op.Op))
	if op.Op != gnmiOpDelete && op.Op != "replace" && op.Op != "update" {
		return fmt.Errorf("%w: %s", errInvalidGNMIOp, op.Op)
	}
	origin := resolveOrigin(op.Origin, defaultOrigin)
	if _, err := parseGNMIPath(origin, op.Path); err != nil {
		return err
	}
	var err error
	if _, op.Encoding, err = parseGNMIEncoding(cmp.Or(op.Encoding, defaultEnc)); err != nil {
		return err
	}
	if op.Encoding != defaultGNMIEncoding {
		return fmt.Errorf("%w: %s", errInvalidGNMIEnc, op.Encoding)
	}
	if op.Op != gnmiOpDelete {
		_, err = encodeGNMITypedValue(op.Encoding, op.ValueJSON)
	}
	return err
}

func dialGNMIConn(req commandRequest, creds resolvedSecrets) (*grpc.ClientConn, error) {
	target := net.JoinHostPort(req.Host, strconv.Itoa(req.Port))
	tlsCfg, err := buildGNMITLSConfig(req.GNMIServerName, creds, req.GNMITLSMode != "tls")
	if err != nil {
		return nil, err
	}
	credsOpt := grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg))
	return grpc.NewClient(target, credsOpt, grpc.WithDefaultCallOptions(grpc.MaxCallRecvMsgSize(maxGNMIResponseBytes)))
}

func buildGNMITLSConfig(serverName string, creds resolvedSecrets, requireClientCert bool) (*tls.Config, error) {
	tlsCfg := &tls.Config{MinVersion: tls.VersionTLS12, ServerName: serverName}
	if strings.TrimSpace(creds.CACertPEM) != "" {
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM([]byte(creds.CACertPEM)) {
			return nil, errInvalidCACertPEM
		}
		tlsCfg.RootCAs = pool
	}
	if requireClientCert {
		if strings.TrimSpace(creds.ClientCertPEM) == "" || strings.TrimSpace(creds.ClientKeyPEM) == "" {
			return nil, errMissingClientCert
		}
		cert, err := tls.X509KeyPair([]byte(creds.ClientCertPEM), []byte(creds.ClientKeyPEM))
		if err != nil {
			return nil, fmt.Errorf("%w: %w", errInvalidGNMITLS, err)
		}
		tlsCfg.Certificates = []tls.Certificate{cert}
	}
	return tlsCfg, nil
}

func withGNMIAuthMetadata(ctx context.Context, creds resolvedSecrets) context.Context {
	pairs := make([]string, 0, 4)
	if creds.Username != "" {
		pairs = append(pairs, "username", creds.Username)
	}
	if creds.Password != "" {
		pairs = append(pairs, "password", creds.Password)
	}
	if len(pairs) == 0 {
		return ctx
	}
	return metadata.NewOutgoingContext(ctx, metadata.Pairs(pairs...))
}

func gnmiResult(req commandRequest, status, errMsg, body, trace string, creds resolvedSecrets) executionResult {
	return executionResult{
		ReturnID:      req.ReturnID,
		Operation:     req.Operation,
		DeviceUID:     req.DeviceUID,
		ConfigKind:    req.ConfigKind,
		VendorSyntax:  req.VendorSyntax,
		Status:        status,
		Error:         redactAllSecrets(errMsg, creds),
		Body:          body,
		TraceRedacted: redactAllSecrets(trace, creds),
		TransportUsed: transportGNMI,
		ConfigFormat:  configFormatForEncoding(req.GNMIEncoding),
	}
}

func (e *executor) runGNMIReturn(parent context.Context, req commandRequest, cfg ncmConfig) executionResult {
	bundle, err := unsealSecretsWithAEADs(cfg.envelopeAEADs, req.ReturnID, req.SealedSecrets)
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", resolvedSecrets{})
	}
	creds := resolvedSecrets(bundle)
	if err := validateNoReservedVariableNames(creds.SecretVariables); err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	if req.Operation == operationGNMISet {
		if len(creds.GNMIOperations) == 0 {
			return gnmiResult(req, "failed", errMissingGNMIOps.Error(), "", "", creds)
		}
		for i := range creds.GNMIOperations {
			if err := validateGNMIOperation(&creds.GNMIOperations[i], req.GNMIOrigin, req.GNMIEncoding); err != nil {
				return gnmiResult(req, "failed", err.Error(), "", "", creds)
			}
		}
	}
	timeoutSec := cfg.DefaultTimeoutSeconds
	if req.TimeoutSeconds > 0 {
		timeoutSec = req.TimeoutSeconds
	}
	ctx, cancel := context.WithTimeout(parent, time.Duration(timeoutSec)*time.Second)
	defer cancel()
	conn, err := dialGNMIConn(req, creds)
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	defer func() { _ = conn.Close() }()
	authCtx, client := withGNMIAuthMetadata(ctx, creds), gnmi.NewGNMIClient(conn)
	switch req.Operation {
	case operationGNMICapabilities:
		return runGNMICapabilities(authCtx, req, client, creds)
	case operationGNMIGet:
		return runGNMIGet(authCtx, req, client, creds)
	case operationGNMISet:
		return runGNMISet(authCtx, req, client, creds)
	default:
		return gnmiResult(req, "failed", "unsupported_operation: "+req.Operation, "", "", creds)
	}
}

func runGNMICapabilities(ctx context.Context, req commandRequest, client gnmi.GNMIClient, creds resolvedSecrets) executionResult {
	resp, err := client.Capabilities(ctx, &gnmi.CapabilityRequest{})
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "gnmi Capabilities failed", creds)
	}
	models := make([]yangModelInfo, 0, len(resp.GetSupportedModels()))
	for _, m := range resp.GetSupportedModels() {
		models = append(models, yangModelInfo{Name: m.GetName(), Organization: m.GetOrganization(), Version: m.GetVersion()})
	}
	encs := make([]string, 0, len(resp.GetSupportedEncodings()))
	for _, enc := range resp.GetSupportedEncodings() {
		encs = append(encs, enc.String())
	}
	readVerified, verifiedPaths, readVerifyErr := verifyGNMIReadEligibility(ctx, req, client, encs, creds)
	capsBytes, err := json.Marshal(gnmiCapabilitiesPayload{
		SupportedModels:    models,
		SupportedEncodings: encs,
		GNMIVersion:        resp.GetGNMIVersion(),
		ReadVerified:       readVerified,
		VerifiedPaths:      verifiedPaths,
		ReadVerifyError:    readVerifyErr,
	})
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	res := gnmiResult(req, "succeeded", "", string(capsBytes), "gnmi Capabilities succeeded", creds)
	res.YANGModels, res.SupportedEncodings = models, encs
	res.GNMIVersion, res.CapabilitiesJSON = resp.GetGNMIVersion(), res.Body
	return res
}

func buildGNMIGetPaths(req commandRequest, defaultRoot bool) ([]*gnmi.Path, []gnmiScopePath, error) {
	if len(req.GNMIScopePaths) > 0 {
		paths := make([]*gnmi.Path, 0, len(req.GNMIScopePaths))
		scopePaths := make([]gnmiScopePath, 0, len(req.GNMIScopePaths))
		for _, sp := range req.GNMIScopePaths {
			p, err := parseGNMIPath(resolveOrigin(sp.Origin, req.GNMIOrigin), sp.Path)
			if err != nil {
				return nil, nil, err
			}
			paths = append(paths, p)
			scopePaths = append(scopePaths, gnmiScopePath{Origin: p.GetOrigin(), Path: formatGNMIRelativePath(p)})
		}
		return paths, scopePaths, nil
	}
	rawPaths := req.GNMIPaths
	if len(rawPaths) == 0 && defaultRoot {
		rawPaths = []string{"/"}
	}
	paths := make([]*gnmi.Path, 0, len(rawPaths))
	scopePaths := make([]gnmiScopePath, 0, len(rawPaths))
	for _, rawPath := range rawPaths {
		p, err := parseGNMIPath(req.GNMIOrigin, rawPath)
		if err != nil {
			return nil, nil, err
		}
		paths = append(paths, p)
		scopePaths = append(scopePaths, gnmiScopePath{Origin: p.GetOrigin(), Path: formatGNMIRelativePath(p)})
	}
	return paths, scopePaths, nil
}

func verifyGNMIReadEligibility(
	ctx context.Context,
	req commandRequest,
	client gnmi.GNMIClient,
	supportedEncs []string,
	creds resolvedSecrets,
) (bool, []string, string) {
	encProto, encName, err := parseGNMIEncoding(req.GNMIEncoding)
	if err != nil {
		return false, nil, err.Error()
	}
	wantEnc := strings.ToUpper(encName)
	encSupported := false
	for _, e := range supportedEncs {
		if strings.EqualFold(strings.TrimSpace(e), wantEnc) {
			encSupported = true
			break
		}
	}
	if !encSupported {
		return false, nil, fmt.Sprintf("encoding_%s_not_supported", encName)
	}
	paths, scopePaths, pErr := buildGNMIGetPaths(req, true)
	if pErr != nil {
		return false, nil, pErr.Error()
	}
	getResp, gErr := client.Get(ctx, &gnmi.GetRequest{
		Type:     gnmi.GetRequest_CONFIG,
		Encoding: encProto,
		Path:     paths,
	})
	if gErr != nil {
		return false, nil, redactAllSecrets(gErr.Error(), creds)
	}
	updates, uErr := decodeGNMIGetUpdates(getResp, encName)
	if uErr != nil {
		return false, nil, redactAllSecrets(uErr.Error(), creds)
	}
	covered, uncovered := checkGNMIScopeCoverage(updates, scopePaths)
	if len(covered) == 0 || len(uncovered) > 0 {
		return false, nil, fmt.Sprintf("gnmi_read_verify_incomplete_coverage: %s", strings.Join(uncovered, ", "))
	}
	return true, covered, ""
}

func runGNMIGet(ctx context.Context, req commandRequest, client gnmi.GNMIClient, creds resolvedSecrets) executionResult {
	enc, _, err := parseGNMIEncoding(req.GNMIEncoding)
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	dataType, _, err := parseGNMIDataType(req.GNMIDataType)
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	paths, scopePaths, err := buildGNMIGetPaths(req, false)
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	resp, err := client.Get(ctx, &gnmi.GetRequest{Type: dataType, Encoding: enc, Path: paths})
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "gnmi Get failed", creds)
	}
	body, err := extractGNMIGetBody(resp, req.GNMIEncoding, req.GNMIDataType, scopePaths)
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "gnmi Get decode failed", creds)
	}
	if len(body) > maxGNMIResponseBytes {
		return gnmiResult(req, "failed", errResultTooLarge.Error(), "", "gnmi Get exceeded max size", creds)
	}
	res := gnmiResult(req, "succeeded", "", body, "gnmi Get succeeded", creds)
	res.ScopePaths = scopePaths
	return res
}

func runGNMISet(ctx context.Context, req commandRequest, client gnmi.GNMIClient, creds resolvedSecrets) executionResult {
	setReq := &gnmi.SetRequest{}
	for _, op := range creds.GNMIOperations {
		p, err := parseGNMIPath(resolveOrigin(op.Origin, req.GNMIOrigin), op.Path)
		if err != nil {
			return gnmiResult(req, "failed", err.Error(), "", "", creds)
		}
		if op.Op == gnmiOpDelete {
			setReq.Delete = append(setReq.Delete, p)
			continue
		}
		tv, err := encodeGNMITypedValue(op.Encoding, op.ValueJSON)
		if err != nil {
			return gnmiResult(req, "failed", err.Error(), "", "", creds)
		}
		upd := &gnmi.Update{Path: p, Val: tv}
		if op.Op == "replace" {
			setReq.Replace = append(setReq.Replace, upd)
		} else {
			setReq.Update = append(setReq.Update, upd)
		}
	}
	resp, err := client.Set(ctx, setReq)
	if err != nil {
		res := gnmiResult(req, "failed", err.Error(), "", "gnmi Set failed", creds)
		if isAmbiguousSetError(err) {
			res.Error = "ambiguous_set_outcome: " + res.Error
		}
		return res
	}
	items := make([]gnmiSetResultItem, 0, len(resp.GetResponse()))
	for _, r := range resp.GetResponse() {
		items = append(items, gnmiSetResultItem{Op: r.GetOp().String(), Path: formatGNMIPath(resp.GetPrefix(), r.GetPath())})
	}
	summaryBytes, err := json.Marshal(gnmiSetSummary{Responses: items, Timestamp: resp.GetTimestamp()})
	if err != nil {
		return gnmiResult(req, "failed", err.Error(), "", "", creds)
	}
	return gnmiResult(req, "succeeded", "", redactAllSecrets(string(summaryBytes), creds), "gnmi Set succeeded", creds)
}

func isAmbiguousSetError(err error) bool {
	st, ok := status.FromError(err)
	if !ok {
		return true
	}
	switch st.Code() {
	case codes.OK, codes.Canceled, codes.Unknown, codes.DeadlineExceeded, codes.AlreadyExists,
		codes.ResourceExhausted, codes.Aborted, codes.Internal, codes.Unavailable, codes.DataLoss:
		return true
	case codes.InvalidArgument, codes.Unauthenticated, codes.PermissionDenied,
		codes.FailedPrecondition, codes.Unimplemented, codes.OutOfRange, codes.NotFound:
		return false
	default:
		return true
	}
}
