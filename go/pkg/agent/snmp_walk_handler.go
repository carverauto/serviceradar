/*
 * Copyright 2025 Carver Automation Corporation.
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

package agent

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/carverauto/serviceradar/go/pkg/agent/snmp"
	"github.com/carverauto/serviceradar/proto"
	"github.com/gosnmp/gosnmp"
)

const (
	commandTypeSNMPWalk = "snmp.walk"

	defaultSNMPWalkPort           = uint16(161)
	defaultSNMPWalkMaxVarbinds    = 250
	minSNMPWalkMaxVarbinds        = 1
	maxSNMPWalkMaxVarbinds        = 1000
	defaultSNMPWalkTimeoutSeconds = 10
	minSNMPWalkTimeoutSeconds     = 1
	maxSNMPWalkTimeoutSeconds     = 30
	defaultSNMPWalkMaxRepetitions = 25
	maxSNMPWalkMaxRepetitions     = 50
	maxSNMPWalkResponseBytes      = 512 * 1024
	maxSNMPWalkPerPacketTimeout   = 3 * time.Second
)

var (
	errSNMPWalkVarbindLimit       = errors.New("snmp walk max_varbinds reached")
	errSNMPWalkByteLimit          = errors.New("snmp walk byte budget reached")
	errSNMPWalkTimeout            = errors.New("snmp walk timeout reached")
	errSNMPWalkInvalidTargetIP    = errors.New("invalid target_ip")
	errSNMPWalkV3AuthRequired     = errors.New("snmpv3 requires v3_auth with username")
	errSNMPWalkMissingCommunity   = errors.New("missing snmp community credential")
	errSNMPWalkRootOIDRequired    = errors.New("root_oid is required")
	errSNMPWalkEmptyOIDArc        = errors.New("invalid root_oid: empty arc")
	errSNMPWalkNonNumericOIDArc   = errors.New("invalid root_oid: non-numeric arc")
	errSNMPWalkUnsupportedVersion = errors.New("unsupported snmp version")
)

type snmpWalkPayload struct {
	TargetIP       string       `json:"target_ip"`
	Port           uint16       `json:"port,omitempty"`
	Version        string       `json:"version,omitempty"`
	Community      string       `json:"community,omitempty"`
	V3Auth         *snmp.V3Auth `json:"v3_auth,omitempty"`
	RootOID        string       `json:"root_oid"`
	MaxVarbinds    int          `json:"max_varbinds,omitempty"`
	TimeoutSeconds int          `json:"timeout_seconds,omitempty"`
	MaxRepetitions int          `json:"max_repetitions,omitempty"`
}

type snmpWalkRequest struct {
	TargetIP       string
	Port           uint16
	Version        snmp.SNMPVersion
	Community      string
	V3Auth         *snmp.V3Auth
	RootOID        string
	MaxVarbinds    int
	TimeoutSeconds int
	MaxRepetitions int
}

type snmpWalkVarbind struct {
	OID   string `json:"oid"`
	Type  string `json:"type"`
	Value string `json:"value"`
}

type snmpWalkResult struct {
	RootOID      string            `json:"root_oid"`
	TargetIP     string            `json:"target_ip"`
	Version      string            `json:"version"`
	DurationMS   int64             `json:"duration_ms"`
	Truncated    bool              `json:"truncated"`
	VarbindCount int               `json:"varbind_count"`
	Varbinds     []snmpWalkVarbind `json:"varbinds"`
}

type snmpWalkRunner interface {
	Walk(rootOID string, walkFn gosnmp.WalkFunc) error
	BulkWalk(rootOID string, walkFn gosnmp.WalkFunc) error
}

func (p *PushLoop) handleSNMPWalk(ctx context.Context, cmd *proto.CommandRequest, sender *controlStreamSender) {
	var payload snmpWalkPayload
	if len(cmd.PayloadJson) > 0 {
		if err := json.Unmarshal(cmd.PayloadJson, &payload); err != nil {
			_ = sender.Send(commandResult(cmd, false, "invalid snmp.walk payload", nil))
			return
		}
	}

	req, err := normalizeSNMPWalkRequest(payload)
	if err != nil {
		_ = sender.Send(commandResult(cmd, false, sanitizeSNMPWalkError(err, req), nil))
		return
	}

	remaining := commandRemainingTimeout(cmd, time.Duration(req.TimeoutSeconds)*time.Second)
	if remaining <= 0 {
		_ = sender.Send(commandResult(cmd, false, "command deadline exceeded", nil))
		return
	}
	walkTimeout := time.Duration(req.TimeoutSeconds) * time.Second
	if remaining < walkTimeout {
		walkTimeout = remaining
	}

	walkCtx, cancel := context.WithTimeout(ctx, walkTimeout)
	defer cancel()

	target := buildSNMPWalkTarget(req, walkTimeout)
	session, err := snmp.NewSession(target)
	if err != nil {
		_ = sender.Send(commandResult(cmd, false, sanitizeSNMPWalkError(err, req), nil))
		return
	}

	session.Context = walkCtx
	session.MaxRepetitions = uint32(req.MaxRepetitions)
	session.Retries = 1
	session.Timeout = perPacketWalkTimeout(walkTimeout)

	if err := session.Connect(); err != nil {
		p.logger.Warn().
			Str("command_id", cmd.CommandId).
			Str("target_ip", req.TargetIP).
			Str("root_oid", req.RootOID).
			Str("version", string(req.Version)).
			Msg("On-demand SNMP walk connect failed")
		_ = sender.Send(commandResult(cmd, false, "snmp connect failed: "+sanitizeSNMPWalkError(err, req), nil))
		return
	}
	defer func() {
		if session.Conn != nil {
			_ = session.Conn.Close()
		}
	}()

	result, err := executeSNMPWalk(walkCtx, session, req)
	if err != nil {
		p.logger.Warn().
			Str("command_id", cmd.CommandId).
			Str("target_ip", req.TargetIP).
			Str("root_oid", req.RootOID).
			Str("version", string(req.Version)).
			Msg("On-demand SNMP walk failed")
		_ = sender.Send(commandResult(cmd, false, "snmp walk failed: "+sanitizeSNMPWalkError(err, req), nil))
		return
	}

	p.logger.Info().
		Str("command_id", cmd.CommandId).
		Str("target_ip", req.TargetIP).
		Str("root_oid", req.RootOID).
		Str("version", string(req.Version)).
		Int("varbind_count", result.VarbindCount).
		Bool("truncated", result.Truncated).
		Int64("duration_ms", result.DurationMS).
		Msg("On-demand SNMP walk completed")

	_ = sender.Send(commandResult(cmd, true, "snmp walk completed", result))
}

func normalizeSNMPWalkRequest(payload snmpWalkPayload) (snmpWalkRequest, error) {
	targetIP := strings.TrimSpace(payload.TargetIP)
	if net.ParseIP(targetIP) == nil {
		return snmpWalkRequest{}, errSNMPWalkInvalidTargetIP
	}

	rootOID, err := validateSNMPWalkRootOID(payload.RootOID)
	if err != nil {
		return snmpWalkRequest{}, err
	}

	version, err := normalizeSNMPWalkVersion(payload.Version)
	if err != nil {
		return snmpWalkRequest{}, err
	}

	port := payload.Port
	if port == 0 {
		port = defaultSNMPWalkPort
	}

	req := snmpWalkRequest{
		TargetIP:       targetIP,
		Port:           port,
		Version:        version,
		Community:      payload.Community,
		V3Auth:         payload.V3Auth,
		RootOID:        rootOID,
		MaxVarbinds:    clampSNMPWalkInt(payload.MaxVarbinds, defaultSNMPWalkMaxVarbinds, minSNMPWalkMaxVarbinds, maxSNMPWalkMaxVarbinds),
		TimeoutSeconds: clampSNMPWalkInt(payload.TimeoutSeconds, defaultSNMPWalkTimeoutSeconds, minSNMPWalkTimeoutSeconds, maxSNMPWalkTimeoutSeconds),
		MaxRepetitions: clampSNMPWalkInt(payload.MaxRepetitions, defaultSNMPWalkMaxRepetitions, 1, maxSNMPWalkMaxRepetitions),
	}

	if version == snmp.Version3 {
		if req.V3Auth == nil || strings.TrimSpace(req.V3Auth.Username) == "" {
			return snmpWalkRequest{}, errSNMPWalkV3AuthRequired
		}
	} else if strings.TrimSpace(req.Community) == "" {
		return snmpWalkRequest{}, errSNMPWalkMissingCommunity
	}

	return req, nil
}

func validateSNMPWalkRootOID(raw string) (string, error) {
	trimmed := strings.TrimPrefix(strings.TrimSpace(raw), ".")
	if trimmed == "" {
		return "", errSNMPWalkRootOIDRequired
	}

	parts := strings.Split(trimmed, ".")
	for _, part := range parts {
		if part == "" {
			return "", errSNMPWalkEmptyOIDArc
		}
		for _, r := range part {
			if r < '0' || r > '9' {
				return "", errSNMPWalkNonNumericOIDArc
			}
		}
	}

	return trimmed, nil
}

func normalizeSNMPWalkVersion(raw string) (snmp.SNMPVersion, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "2", "2c", "v2", "v2c":
		return snmp.Version2c, nil
	case "1", "v1":
		return snmp.Version1, nil
	case "3", "v3":
		return snmp.Version3, nil
	default:
		return "", errSNMPWalkUnsupportedVersion
	}
}

func clampSNMPWalkInt(value, fallback, minVal, maxVal int) int {
	if value <= 0 {
		return fallback
	}
	if value < minVal {
		return minVal
	}
	if value > maxVal {
		return maxVal
	}
	return value
}

func buildSNMPWalkTarget(req snmpWalkRequest, timeout time.Duration) *snmp.Target {
	return &snmp.Target{
		Host:      req.TargetIP,
		Port:      req.Port,
		Version:   req.Version,
		Community: req.Community,
		V3Auth:    req.V3Auth,
		Timeout:   snmp.Duration(timeout),
		Retries:   1,
	}
}

func perPacketWalkTimeout(total time.Duration) time.Duration {
	if total <= 0 {
		return maxSNMPWalkPerPacketTimeout
	}
	half := total / 2
	if half <= 0 {
		return total
	}
	if half > maxSNMPWalkPerPacketTimeout {
		return maxSNMPWalkPerPacketTimeout
	}
	return half
}

func executeSNMPWalk(ctx context.Context, runner snmpWalkRunner, req snmpWalkRequest) (snmpWalkResult, error) {
	start := time.Now()
	varbinds := make([]snmpWalkVarbind, 0, min(req.MaxVarbinds, 64))
	byteBudget := 0
	truncated := false
	gosnmpRoot := "." + req.RootOID

	visit := func(pdu gosnmp.SnmpPDU) error {
		if ctx.Err() != nil {
			truncated = true
			return errSNMPWalkTimeout
		}
		if len(varbinds) >= req.MaxVarbinds {
			truncated = true
			return errSNMPWalkVarbindLimit
		}

		vb := formatSNMPWalkPDU(pdu)
		vbBytes := len(vb.OID) + len(vb.Type) + len(vb.Value) + 32
		if byteBudget+vbBytes > maxSNMPWalkResponseBytes {
			truncated = true
			return errSNMPWalkByteLimit
		}

		byteBudget += vbBytes
		varbinds = append(varbinds, vb)
		return nil
	}

	var err error
	if req.Version == snmp.Version1 {
		err = runner.Walk(gosnmpRoot, visit)
	} else {
		err = runner.BulkWalk(gosnmpRoot, visit)
	}

	if err != nil && !isSNMPWalkTruncationError(err) {
		if errors.Is(err, context.DeadlineExceeded) && len(varbinds) > 0 {
			truncated = true
		} else {
			return snmpWalkResult{}, err
		}
	}

	return snmpWalkResult{
		RootOID:      req.RootOID,
		TargetIP:     req.TargetIP,
		Version:      string(req.Version),
		DurationMS:   time.Since(start).Milliseconds(),
		Truncated:    truncated,
		VarbindCount: len(varbinds),
		Varbinds:     varbinds,
	}, nil
}

func isSNMPWalkTruncationError(err error) bool {
	return errors.Is(err, errSNMPWalkVarbindLimit) ||
		errors.Is(err, errSNMPWalkByteLimit) ||
		errors.Is(err, errSNMPWalkTimeout)
}

func formatSNMPWalkPDU(pdu gosnmp.SnmpPDU) snmpWalkVarbind {
	oid := strings.TrimPrefix(strings.TrimSpace(pdu.Name), ".")
	typ := snmpPDUTypeLabel(pdu.Type)
	val := formatSNMPWalkValue(pdu)

	return snmpWalkVarbind{
		OID:   oid,
		Type:  typ,
		Value: val,
	}
}

func snmpPDUTypeLabel(t gosnmp.Asn1BER) string {
	switch t {
	case gosnmp.OctetString:
		return "OCTET STRING"
	case gosnmp.Integer:
		return "INTEGER"
	case gosnmp.ObjectIdentifier:
		return "OBJECT IDENTIFIER"
	case gosnmp.Counter32:
		return "Counter32"
	case gosnmp.Counter64:
		return "Counter64"
	case gosnmp.Gauge32:
		return "Gauge32"
	case gosnmp.TimeTicks:
		return "TimeTicks"
	case gosnmp.IPAddress:
		return "IPAddress"
	case gosnmp.Opaque:
		return "Opaque"
	case gosnmp.BitString:
		return "BITS"
	case gosnmp.Boolean:
		return "BOOLEAN"
	case gosnmp.Null:
		return "NULL"
	case gosnmp.NoSuchObject:
		return "NoSuchObject"
	case gosnmp.NoSuchInstance:
		return "NoSuchInstance"
	case gosnmp.EndOfMibView:
		return "EndOfMibView"
	case gosnmp.Uinteger32:
		return "Uinteger32"
	case gosnmp.ObjectDescription:
		return "ObjectDescription"
	case gosnmp.NsapAddress:
		return "NsapAddress"
	case gosnmp.OpaqueFloat:
		return "OpaqueFloat"
	case gosnmp.OpaqueDouble:
		return "OpaqueDouble"
	case gosnmp.EndOfContents:
		return "Unknown"
	default:
		return fmt.Sprintf("Type(%d)", t)
	}
}

func formatSNMPWalkValue(pdu gosnmp.SnmpPDU) string {
	switch pdu.Type {
	case gosnmp.OctetString:
		switch v := pdu.Value.(type) {
		case []byte:
			if utf8.Valid(v) && isPrintableSNMPBytes(v) {
				return string(v)
			}
			return "0x" + hex.EncodeToString(v)
		case string:
			return v
		default:
			return fmt.Sprintf("%v", pdu.Value)
		}
	case gosnmp.ObjectIdentifier:
		return strings.TrimPrefix(fmt.Sprintf("%v", pdu.Value), ".")
	case gosnmp.TimeTicks:
		return strconv.FormatUint(gosnmp.ToBigInt(pdu.Value).Uint64(), 10)
	case gosnmp.Counter32, gosnmp.Counter64, gosnmp.Gauge32, gosnmp.Integer:
		return gosnmp.ToBigInt(pdu.Value).String()
	case gosnmp.Null, gosnmp.NoSuchObject, gosnmp.NoSuchInstance, gosnmp.EndOfMibView:
		return ""
	case gosnmp.EndOfContents,
		gosnmp.Boolean,
		gosnmp.BitString,
		gosnmp.ObjectDescription,
		gosnmp.IPAddress,
		gosnmp.Opaque,
		gosnmp.NsapAddress,
		gosnmp.Uinteger32,
		gosnmp.OpaqueFloat,
		gosnmp.OpaqueDouble:
		if pdu.Value == nil {
			return ""
		}
		return fmt.Sprintf("%v", pdu.Value)
	default:
		if pdu.Value == nil {
			return ""
		}
		return fmt.Sprintf("%v", pdu.Value)
	}
}

func isPrintableSNMPBytes(b []byte) bool {
	for _, c := range b {
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return false
		}
		if c == 0x7f {
			return false
		}
	}
	return true
}

func sanitizeSNMPWalkError(err error, req snmpWalkRequest) string {
	if err == nil {
		return ""
	}
	msg := err.Error()
	secrets := []string{req.Community}
	if req.V3Auth != nil {
		secrets = append(secrets, req.V3Auth.AuthPassword, req.V3Auth.PrivPassword)
	}
	for _, secret := range secrets {
		if secret != "" {
			msg = strings.ReplaceAll(msg, secret, "[REDACTED]")
		}
	}
	return msg
}
