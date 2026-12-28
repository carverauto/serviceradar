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

// Package snmp pkg/agent/snmp/client.go
package snmp

import (
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/gosnmp/gosnmp"
)

// SNMPClientImpl implements the SNMPClient interface using gosnmp.
//
// A session lives only as long as one poll. gosnmp allocates a 64 KiB receive
// buffer on every Connect and keeps it for the life of its GoSNMP value, so each
// session is a fresh GoSNMP that is dropped when the session closes; reusing one
// value would pin that buffer per target between polls.
type SNMPClientImpl struct {
	// client holds the target's session parameters and is never connected
	// itself. Its SNMPv3 security parameters and context engine ID carry the
	// engine discovered by one session into the next, so a new session does
	// not repeat discovery.
	client     *gosnmp.GoSNMP
	session    *gosnmp.GoSNMP // the open session, nil when none is open
	target     *Target
	mu         sync.RWMutex
	lastError  error
	reconnects int
	closes     int
}

// SNMPError wraps SNMP-specific errors with additional context.
type SNMPError struct {
	Op      string
	Target  string
	OID     string
	Wrapped error
}

func (e *SNMPError) Error() string {
	return fmt.Sprintf("SNMP %s failed for target %s: %v", e.Op, e.Target, e.Wrapped)
}

func (e *SNMPError) Unwrap() error {
	return e.Wrapped
}

func newSNMPClient(target *Target) (SNMPClient, error) {
	if err := validateTarget(target); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrInvalidTargetConfig, err)
	}

	client, err := newGoSNMP(target)
	if err != nil {
		return nil, err
	}

	return &SNMPClientImpl{
		client: client,
		target: target,
	}, nil
}

// NewSession validates target and builds an unconnected gosnmp session sharing
// the collector's SNMPv1/v2c/v3 configuration and protocol contract tables.
func NewSession(target *Target) (*gosnmp.GoSNMP, error) {
	if err := validateTarget(target); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrInvalidTargetConfig, err)
	}

	return newGoSNMP(target)
}

// newGoSNMP builds an unconnected gosnmp session for target.
func newGoSNMP(target *Target) (*gosnmp.GoSNMP, error) {
	client := &gosnmp.GoSNMP{
		Target:             target.Host,
		Port:               target.Port,
		Community:          target.Community,
		Timeout:            time.Duration(target.Timeout),
		Retries:            target.Retries,
		ExponentialTimeout: true,
		MaxOids:            gosnmp.MaxOids,
	}

	// Set SNMP version based on configuration
	switch target.Version {
	case Version1:
		client.Version = gosnmp.Version1
	case Version2c:
		client.Version = gosnmp.Version2c
	case Version3:
		if err := applySNMPv3(client, target); err != nil {
			return nil, err
		}
	default:
		return nil, fmt.Errorf("%w: %v", ErrUnsupportedSNMPVersion, target.Version)
	}

	return client, nil
}

// reopenSessionUnlessClosed returns the open session, reopening one only if
// Close has not been called since the caller observed closes.
func (s *SNMPClientImpl) reopenSessionUnlessClosed(closes int) (*gosnmp.GoSNMP, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.closes != closes {
		return nil, &SNMPError{
			Op:      "get",
			Target:  s.target.Host,
			Wrapped: ErrSNMPClientClosed,
		}
	}

	return s.openSessionLocked()
}

// openSession returns the open session, opening one (a UDP socket) if none is.
func (s *SNMPClientImpl) openSession() (*gosnmp.GoSNMP, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	return s.openSessionLocked()
}

// openSessionLocked is openSession for a caller that holds s.mu.
func (s *SNMPClientImpl) openSessionLocked() (*gosnmp.GoSNMP, error) {
	if s.session != nil {
		return s.session, nil
	}

	session, err := newGoSNMP(s.target)
	if err == nil {
		session.SecurityParameters = s.client.SecurityParameters
		session.ContextEngineID = s.client.ContextEngineID
		err = session.Connect()
	}

	if err != nil {
		s.lastError = &SNMPError{
			Op:      "connect",
			Target:  s.target.Host,
			Wrapped: err,
		}

		return nil, s.lastError
	}

	s.session = session

	return session, nil
}

// rememberEngine keeps the SNMPv3 context engine ID a session learned during
// engine discovery for the sessions after it. It runs on the polling goroutine,
// which is the only one that writes the session's fields.
func (s *SNMPClientImpl) rememberEngine(session *gosnmp.GoSNMP) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.client.ContextEngineID = session.ContextEngineID
}

// rememberLatestEngine keeps the SNMPv3 context engine ID the latest open
// session learned during engine discovery for the sessions after it.
func (s *SNMPClientImpl) rememberLatestEngine() {
	s.mu.RLock()
	session := s.session
	s.mu.RUnlock()

	if session != nil {
		s.rememberEngine(session)
	}
}

const maxConsecutiveDeadHostLeafTimeouts = 2

// Get implements SNMPClient interface.
func (s *SNMPClientImpl) Get(oids []string) (map[string]interface{}, error) {
	allResults := make(map[string]interface{})
	if len(oids) == 0 {
		return allResults, nil
	}

	s.mu.Lock()
	closes := s.closes
	_, err := s.openSessionLocked()
	s.mu.Unlock()

	if err != nil {
		return nil, err
	}
	defer s.rememberLatestEngine()

	var errs []error
	consecutiveLeafTimeouts := 0
	aborted := false

	for i := 0; i < len(oids) && !aborted; i += gosnmp.MaxOids {
		end := i + gosnmp.MaxOids
		if end > len(oids) {
			end = len(oids)
		}

		chunk := oids[i:end]
		s.getChunkWithFallback(chunk, false, closes, allResults, &errs, &consecutiveLeafTimeouts, &aborted)
	}

	if len(errs) > 0 {
		joined := errors.Join(errs...)
		if len(allResults) == 0 {
			return nil, joined
		}

		return allResults, joined
	}

	return allResults, nil
}

func (s *SNMPClientImpl) getChunkWithFallback(
	chunk []string,
	isFallback bool,
	closes int,
	allResults map[string]interface{},
	errs *[]error,
	consecutiveLeafTimeouts *int,
	aborted *bool,
) {
	if len(chunk) == 0 || *aborted {
		return
	}

	session, err := s.reopenSessionUnlessClosed(closes)
	if err != nil {
		*errs = append(*errs, err)
		*aborted = true

		return
	}

	if isFallback && s.target != nil {
		session.Retries = 0
	}

	result, err := session.Get(chunk)

	if isFallback && s.target != nil {
		session.Retries = s.target.Retries
	}

	if err != nil {
		s.handleError(session, err)

		if len(chunk) > 1 {
			s.splitAndFetchChunk(chunk, closes, allResults, errs, consecutiveLeafTimeouts, aborted)

			return
		}

		*errs = append(*errs, &SNMPError{
			Op:      "get",
			Target:  s.target.Host,
			OID:     chunk[0],
			Wrapped: err,
		})

		if len(allResults) == 0 {
			*consecutiveLeafTimeouts++
			if *consecutiveLeafTimeouts >= maxConsecutiveDeadHostLeafTimeouts {
				*aborted = true
			}
		}

		return
	}

	// Host responded over UDP, so any prior transport timeout streak ends.
	*consecutiveLeafTimeouts = 0

	if result == nil {
		if len(chunk) > 1 {
			s.splitAndFetchChunk(chunk, closes, allResults, errs, consecutiveLeafTimeouts, aborted)

			return
		}

		*errs = append(*errs, &SNMPError{
			Op:      "get",
			Target:  s.target.Host,
			OID:     chunk[0],
			Wrapped: fmt.Errorf("%w: empty SNMP response for %s", ErrSNMPGet, chunk[0]),
		})

		return
	}

	if result.Error != gosnmp.NoError {
		// Received a valid SNMP response PDU; keep the session open and isolate bad OIDs.
		if len(chunk) > 1 {
			s.splitAndFetchChunk(chunk, closes, allResults, errs, consecutiveLeafTimeouts, aborted)

			return
		}

		*errs = append(*errs, &SNMPError{
			Op:      "get",
			Target:  s.target.Host,
			OID:     chunk[0],
			Wrapped: fmt.Errorf("%w: %s (index %d) for %s", ErrSNMPGet, result.Error.String(), result.ErrorIndex, chunk[0]),
		})

		return
	}

	chunkResults, err := s.collectChunkResults(result.Variables)
	if err != nil {
		if len(chunk) > 1 {
			s.splitAndFetchChunk(chunk, closes, allResults, errs, consecutiveLeafTimeouts, aborted)

			return
		}

		*errs = append(*errs, &SNMPError{
			Op:      "convert",
			Target:  s.target.Host,
			OID:     chunk[0],
			Wrapped: err,
		})

		return
	}

	for name, value := range chunkResults {
		allResults[name] = value
	}
}

func (s *SNMPClientImpl) splitAndFetchChunk(
	chunk []string,
	closes int,
	allResults map[string]interface{},
	errs *[]error,
	consecutiveLeafTimeouts *int,
	aborted *bool,
) {
	mid := len(chunk) / 2
	s.getChunkWithFallback(chunk[:mid], true, closes, allResults, errs, consecutiveLeafTimeouts, aborted)
	if !*aborted {
		s.getChunkWithFallback(chunk[mid:], true, closes, allResults, errs, consecutiveLeafTimeouts, aborted)
	}
}

func (s *SNMPClientImpl) collectChunkResults(variables []gosnmp.SnmpPDU) (map[string]interface{}, error) {
	results := make(map[string]interface{}, len(variables))

	for _, variable := range variables {
		value, err := s.convertVariable(variable)
		if err != nil {
			if isSkippableValueError(err) {
				continue
			}

			return nil, err
		}

		results[variable.Name] = value
	}

	return results, nil
}

func isSkippableValueError(err error) bool {
	return errors.Is(err, ErrSNMPNoSuchObject) ||
		errors.Is(err, ErrSNMPNoSuchInstance) ||
		errors.Is(err, ErrSNMPEndOfMibView)
}

// Walk implements SNMPClient interface.
//
// The subtree rooted at oid is retrieved with GETBULK on v2c/v3 and with GETNEXT
// on v1, which has no GETBULK PDU. The walk is bounded by maxRows and timeout: a
// table that keeps producing rows (or a device that answers slowly) stops at the
// bound instead of stalling the collector, and the rows gathered before the bound
// are returned alongside ErrSNMPWalkRowLimit / ErrSNMPWalkTimeout so a partial
// table is still usable.
func (s *SNMPClientImpl) Walk(oid string, maxRows int, timeout time.Duration) ([]WalkResult, error) {
	session, err := s.openSession()
	if err != nil {
		return nil, err
	}
	defer s.rememberEngine(session)

	collector := newWalkCollector(s, oid, maxRows, timeout)

	if usesBulkWalk(session.Version) {
		err = session.BulkWalk(oid, collector.visit)
	} else {
		err = session.Walk(oid, collector.visit)
	}

	if err != nil {
		// A bound is not a transport failure - the connection is still usable and
		// the rows collected so far are real, so hand them back with the reason.
		if isWalkBoundError(err) {
			return collector.results, err
		}

		s.handleError(session, err)

		return nil, &SNMPError{
			Op:      "walk",
			Target:  s.target.Host,
			Wrapped: err,
		}
	}

	return collector.results, nil
}

// walkCollector accumulates the rows a walk visits. It converts each PDU with the
// same rules as a GET response and enforces the walk's row and time bounds.
type walkCollector struct {
	client   *SNMPClientImpl
	rootOID  string
	maxRows  int
	deadline time.Time
	results  []WalkResult
}

// newWalkCollector creates a collector bounded by maxRows and timeout, falling
// back to the package defaults when either is unset.
func newWalkCollector(client *SNMPClientImpl, rootOID string, maxRows int, timeout time.Duration) *walkCollector {
	if maxRows <= 0 {
		maxRows = defaultWalkMaxRows
	}

	if timeout <= 0 {
		timeout = defaultWalkTimeout
	}

	return &walkCollector{
		client:   client,
		rootOID:  rootOID,
		maxRows:  maxRows,
		deadline: time.Now().Add(timeout),
		results:  make([]WalkResult, 0, defaultWalkResultCapacity),
	}
}

// visit implements gosnmp.WalkFunc; returning an error stops the walk.
func (w *walkCollector) visit(variable gosnmp.SnmpPDU) error {
	if len(w.results) >= w.maxRows {
		return fmt.Errorf("%w: %s after %d rows", ErrSNMPWalkRowLimit, w.rootOID, w.maxRows)
	}

	if time.Now().After(w.deadline) {
		return fmt.Errorf("%w: %s after %d rows", ErrSNMPWalkTimeout, w.rootOID, len(w.results))
	}

	value, err := w.client.convertVariable(variable)
	if err != nil {
		if isSkippableValueError(err) {
			return nil
		}

		return err
	}

	w.results = append(w.results, WalkResult{
		OID:   variable.Name,
		Index: walkIndex(w.rootOID, variable.Name),
		Value: value,
	})

	return nil
}

// isWalkBoundError reports whether a walk stopped because it hit one of its
// configured bounds rather than because the device or transport failed.
func isWalkBoundError(err error) bool {
	return errors.Is(err, ErrSNMPWalkRowLimit) || errors.Is(err, ErrSNMPWalkTimeout)
}

// usesBulkWalk reports whether a walk should use GETBULK. SNMPv1 has no GETBULK
// PDU, so it walks with GETNEXT instead.
func usesBulkWalk(version gosnmp.SnmpVersion) bool {
	return version != gosnmp.Version1
}

// walkIndex returns the OID suffix identifying a walked row - the part of oid
// below rootOID. Values from parallel column subtrees that share an index belong
// to the same table row, which is what makes the columns joinable.
func walkIndex(rootOID, oid string) string {
	root := strings.TrimPrefix(rootOID, ".")
	trimmed := strings.TrimPrefix(oid, ".")

	switch {
	case trimmed == root:
		// The walked root is itself a leaf instance, so there is no row index.
		return ""
	case strings.HasPrefix(trimmed, root+"."):
		return strings.TrimPrefix(trimmed, root+".")
	default:
		return ""
	}
}

// Close implements SNMPClient interface. The next request opens a new session.
func (s *SNMPClientImpl) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.closes++

	return s.closeLocked()
}

// closeLocked closes the open session, if any, and drops it with its receive
// buffer. The caller holds s.mu.
func (s *SNMPClientImpl) closeLocked() error {
	if s.session == nil {
		return nil
	}

	// A session that failed to close is not reused either.
	conn := s.session.Conn
	s.session = nil

	return conn.Close()
}

// GetLastError returns the last error encountered.
func (s *SNMPClientImpl) GetLastError() error {
	s.mu.RLock()
	defer s.mu.RUnlock()

	return s.lastError
}

// handleError records a failed request and closes its session, so the next
// request reconnects on a fresh socket instead of abandoning this one open. A
// session Close already dropped is not counted as a reconnect.
func (s *SNMPClientImpl) handleError(session *gosnmp.GoSNMP, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.lastError = err
	if s.session != session {
		return
	}

	s.reconnects++

	_ = s.closeLocked()
}

// convertVariable converts an SNMP variable to the appropriate Go type.
func (*SNMPClientImpl) convertVariable(variable gosnmp.SnmpPDU) (interface{}, error) {
	// Map of SNMP types to conversion functions
	conversionMap := map[gosnmp.Asn1BER]func(gosnmp.SnmpPDU) interface{}{
		gosnmp.Boolean:          convertBoolean,
		gosnmp.BitString:        convertBitString,
		gosnmp.Null:             convertNull,
		gosnmp.Opaque:           convertOpaque,
		gosnmp.NsapAddress:      convertNsapAddress,
		gosnmp.Uinteger32:       convertUinteger32,
		gosnmp.OpaqueFloat:      convertOpaqueFloat,
		gosnmp.OpaqueDouble:     convertOpaqueDouble,
		gosnmp.Integer:          convertInteger,
		gosnmp.ObjectIdentifier: convertObjectIdentifier,
		gosnmp.IPAddress:        convertIPAddress,
		gosnmp.Counter32:        convertCounter32,
		gosnmp.Gauge32:          convertCounter32Gauge32,
		gosnmp.Counter64:        convertCounter64,
		gosnmp.TimeTicks:        convertTimeTicks,
	}

	// Check for types that need an error return
	if variable.Type == gosnmp.NoSuchObject {
		return convertNoSuchObject(variable)
	}

	if variable.Type == gosnmp.NoSuchInstance {
		return convertNoSuchInstance(variable)
	}

	if variable.Type == gosnmp.EndOfMibView {
		return convertEndOfMibView(variable)
	}

	// Check for EndOfContents and UnknownType explicitly
	if variable.Type == gosnmp.UnknownType {
		return convertEndOfContents(variable)
	}

	if variable.Type == gosnmp.ObjectDescription {
		return convertObjectDescription(variable)
	}

	if variable.Type == gosnmp.OctetString {
		return convertOctetString(variable)
	}

	// Look up the appropriate conversion function
	if convertFunc, found := conversionMap[variable.Type]; found {
		return convertFunc(variable), nil
	}

	// Handle the case where the type is not in the map
	return nil, fmt.Errorf("%w: %v", ErrUnsupportedSNMPType, variable.Type)
}

func convertBoolean(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(bool)
}

func convertBitString(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value // Needs custom decoding
}

func convertNull(gosnmp.SnmpPDU) interface{} {
	return nil
}

func convertObjectDescription(variable gosnmp.SnmpPDU) (interface{}, error) {
	bytes, ok := variable.Value.([]byte)
	if !ok {
		return nil, fmt.Errorf("%w: ObjectDescription expected []byte, got %T", ErrSNMPConvert, variable.Value)
	}

	return string(bytes), nil
}

func convertOpaque(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value // Needs custom decoding
}

func convertNsapAddress(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value
}

func convertUinteger32(variable gosnmp.SnmpPDU) interface{} {
	return uint64(variable.Value.(uint))
}

func convertOpaqueFloat(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(float32)
}

func convertOpaqueDouble(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(float64)
}

func convertInteger(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(int)
}

func convertOctetString(variable gosnmp.SnmpPDU) (interface{}, error) {
	bytes, ok := variable.Value.([]byte)
	if !ok {
		return nil, fmt.Errorf("%w: OctetString expected []byte, got %T", ErrSNMPConvert, variable.Value)
	}

	return string(bytes), nil
}

func convertObjectIdentifier(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(string)
}

func convertIPAddress(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(string)
}

func convertCounter32Gauge32(variable gosnmp.SnmpPDU) interface{} {
	return uint64(variable.Value.(uint))
}

func convertCounter32(variable gosnmp.SnmpPDU) interface{} {
	return CounterValue{Value: uint64(variable.Value.(uint)), Width: 32}
}

func convertCounter64(variable gosnmp.SnmpPDU) interface{} {
	return CounterValue{Value: variable.Value.(uint64), Width: 64}
}

func convertTimeTicks(variable gosnmp.SnmpPDU) interface{} {
	return variable.Value.(uint32)
}

func convertNoSuchObject(gosnmp.SnmpPDU) (interface{}, error) {
	return nil, ErrSNMPNoSuchObject
}

func convertNoSuchInstance(gosnmp.SnmpPDU) (interface{}, error) {
	return nil, ErrSNMPNoSuchInstance
}

func convertEndOfMibView(gosnmp.SnmpPDU) (interface{}, error) {
	return nil, ErrSNMPEndOfMibView
}

// Handle the combined case for EndOfContents and UnknownType.
func convertEndOfContents(variable gosnmp.SnmpPDU) (interface{}, error) {
	if variable.Type == gosnmp.UnknownType {
		return nil, ErrSNMPUnknownType
	}

	return nil, ErrSNMPEndOfContents
}

// validateTarget performs basic validation of target configuration.
func validateTarget(target *Target) error {
	if target == nil {
		return ErrNilTargetConfig
	}

	if target.Host == "" {
		return ErrTargetHostRequired
	}

	if target.Port == 0 {
		target.Port = defaultPort
	}

	if target.Timeout == 0 {
		target.Timeout = Duration(defaultTimeout)
	}

	if target.Retries == 0 {
		target.Retries = defaultRetries
	}

	return nil
}

func applySNMPv3(client *gosnmp.GoSNMP, target *Target) error {
	if target.V3Auth == nil {
		return fmt.Errorf("%w: SNMPv3 requires V3Auth configuration", ErrInvalidTargetConfig)
	}

	flags, err := securityLevelToMsgFlags(target.V3Auth.SecurityLevel)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrInvalidTargetConfig, err)
	}

	usm := &gosnmp.UsmSecurityParameters{
		UserName: target.V3Auth.Username,
	}

	if flags == gosnmp.AuthNoPriv || flags == gosnmp.AuthPriv {
		authProto, err := authProtocolToGoSNMP(target.V3Auth.AuthProtocol)
		if err != nil {
			return fmt.Errorf("%w: %w", ErrInvalidTargetConfig, err)
		}

		if strings.TrimSpace(target.V3Auth.AuthPassword) == "" {
			return fmt.Errorf("%w: %w", ErrInvalidTargetConfig, ErrIncompleteSNMPv3Auth)
		}

		usm.AuthenticationProtocol = authProto
		usm.AuthenticationPassphrase = target.V3Auth.AuthPassword
	}

	if flags == gosnmp.AuthPriv {
		privProto, err := privProtocolToGoSNMP(target.V3Auth.PrivProtocol)
		if err != nil {
			return fmt.Errorf("%w: %w", ErrInvalidTargetConfig, err)
		}

		if strings.TrimSpace(target.V3Auth.PrivPassword) == "" {
			return fmt.Errorf("%w: %w", ErrInvalidTargetConfig, ErrIncompleteSNMPv3Auth)
		}

		usm.PrivacyProtocol = privProto
		usm.PrivacyPassphrase = target.V3Auth.PrivPassword
	}

	client.Version = gosnmp.Version3
	client.SecurityModel = gosnmp.UserSecurityModel
	client.MsgFlags = flags
	client.SecurityParameters = usm

	return nil
}

// The SNMPv3 names this agent accepts, keyed as compactProtocol folds them.
// Core offers a fixed list of names in its forms; the shared fixture
// testdata/snmpv3_protocol_contract.json and TestSNMPv3ProtocolContract hold
// these tables and that list to the same set of levels and protocols.

func securityLevelsByName() map[string]gosnmp.SnmpV3MsgFlags {
	return map[string]gosnmp.SnmpV3MsgFlags{
		"":             gosnmp.NoAuthNoPriv,
		"noauthnopriv": gosnmp.NoAuthNoPriv,
		"authnopriv":   gosnmp.AuthNoPriv,
		"authpriv":     gosnmp.AuthPriv,
	}
}

func authProtocolsByName() map[string]gosnmp.SnmpV3AuthProtocol {
	return map[string]gosnmp.SnmpV3AuthProtocol{
		"md5":    gosnmp.MD5,
		"sha":    gosnmp.SHA,
		"sha1":   gosnmp.SHA,
		"sha224": gosnmp.SHA224,
		"sha256": gosnmp.SHA256,
		"sha384": gosnmp.SHA384,
		"sha512": gosnmp.SHA512,
	}
}

func privProtocolsByName() map[string]gosnmp.SnmpV3PrivProtocol {
	return map[string]gosnmp.SnmpV3PrivProtocol{
		"des":     gosnmp.DES,
		"aes":     gosnmp.AES,
		"aes128":  gosnmp.AES,
		"aes192":  gosnmp.AES192,
		"aes256":  gosnmp.AES256,
		"aes192c": gosnmp.AES192C,
		"aes256c": gosnmp.AES256C,
	}
}

func securityLevelToMsgFlags(sl SecurityLevel) (gosnmp.SnmpV3MsgFlags, error) {
	flags, ok := securityLevelsByName()[compactProtocol(string(sl))]
	if !ok {
		return 0, fmt.Errorf("%w: %s", ErrUnknownSNMPSecurityLevel, sl)
	}

	return flags, nil
}

func authProtocolToGoSNMP(ap AuthProtocol) (gosnmp.SnmpV3AuthProtocol, error) {
	name := compactProtocol(string(ap))
	if name == "" {
		return 0, fmt.Errorf("%w: auth protocol is required", ErrUnknownSNMPAuthProtocol)
	}

	protocol, ok := authProtocolsByName()[name]
	if !ok {
		return 0, fmt.Errorf("%w: %s", ErrUnknownSNMPAuthProtocol, ap)
	}

	return protocol, nil
}

func privProtocolToGoSNMP(pp PrivProtocol) (gosnmp.SnmpV3PrivProtocol, error) {
	name := compactProtocol(string(pp))
	if name == "" {
		return 0, fmt.Errorf("%w: privacy protocol is required", ErrUnknownSNMPPrivProtocol)
	}

	protocol, ok := privProtocolsByName()[name]
	if !ok {
		return 0, fmt.Errorf("%w: %s", ErrUnknownSNMPPrivProtocol, pp)
	}

	return protocol, nil
}

func compactProtocol(value string) string {
	trimmed := strings.ToLower(strings.TrimSpace(value))
	trimmed = strings.ReplaceAll(trimmed, "-", "")
	trimmed = strings.ReplaceAll(trimmed, "_", "")

	return trimmed
}
