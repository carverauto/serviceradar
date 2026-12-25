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

package snmp

import (
	"errors"
	"fmt"
)

var (
	errInvalidDuration  = errors.New("invalid duration")
	ErrInvalidFloatType = errors.New("invalid float type")

	// SNMPConfig error types.
	errOIDNameTooLong      = errors.New("OID name is too long")
	errOIDDuplicate        = errors.New("duplicate OID name")
	errNodeAddressRequired = fmt.Errorf("node_address is required")
	errListenAddrRequired  = fmt.Errorf("listen_addr is required")
	errPartitionRequired   = fmt.Errorf("partition is required")
	errNoTargets           = fmt.Errorf("at least one target must be configured")
	errNoOIDs              = fmt.Errorf("at least one OID must be configured")
	errInvalidOID          = fmt.Errorf("invalid OID format")
	errInvalidTargetName   = fmt.Errorf("invalid target name")
	errDuplicateTargetName = fmt.Errorf("duplicate target name")
	errInvalidHostAddress  = fmt.Errorf("invalid host address")
	errInvalidDataType     = fmt.Errorf("invalid data type")
	errInvalidScale        = fmt.Errorf("scale factor must be greater than 0")
	errEmptyOIDName        = fmt.Errorf("OID name cannot be empty")
	errInvalidOIDMode      = fmt.Errorf("invalid OID mode")
	errInvalidWalkMaxRows  = fmt.Errorf("max_rows must not be negative")
	errInvalidWalkTimeout  = fmt.Errorf("walk_timeout must not be negative")

	// Service error types.

	ErrServiceNotStarted        = errors.New("service not started")
	ErrStoppingCollectors       = errors.New("errors stopping collectors")
	ErrTargetExists             = errors.New("target already exists")
	ErrTargetNotFound           = errors.New("target not found")
	ErrInvalidServiceType       = errors.New("invalid service type")
	errFailedToCreateCollector  = errors.New("failed to create collector")
	errFailedToCreateAggregator = errors.New("failed to create aggregator")
	errFailedToStartCollector   = errors.New("failed to start collector")
	errFailedToStopCollector    = errors.New("failed to stop collector")
	errInvalidConfig            = errors.New("invalid configuration")
	errFailedToInitTarget       = errors.New("failed to initialize target")

	// Client error types.

	ErrNotImplemented           = errors.New("not implemented")
	ErrInvalidTargetConfig      = errors.New("invalid target configuration")
	ErrNilTargetConfig          = errors.New("target configuration is nil")
	ErrTargetHostRequired       = errors.New("target host is required")
	ErrUnsupportedSNMPVersion   = errors.New("unsupported SNMP version")
	ErrUnknownSNMPAuthProtocol  = errors.New("unknown SNMPv3 auth protocol")
	ErrUnknownSNMPPrivProtocol  = errors.New("unknown SNMPv3 privacy protocol")
	ErrUnknownSNMPSecurityLevel = errors.New("unknown SNMPv3 security level")
	ErrIncompleteSNMPv3Auth     = errors.New("incomplete SNMPv3 authentication configuration")
	ErrSNMPConnect              = errors.New("SNMP connect failed")
	ErrSNMPGet                  = errors.New("SNMP get failed")
	ErrSNMPClientClosed         = errors.New("SNMP client closed")
	ErrSNMPWalk                 = errors.New("SNMP walk failed")
	ErrSNMPWalkRowLimit         = errors.New("SNMP walk stopped at row limit")
	ErrSNMPWalkTimeout          = errors.New("SNMP walk stopped at timeout")
	ErrSNMPConvert              = errors.New("SNMP convert failed")
	ErrSNMPNoSuchObject         = errors.New("SNMP NoSuchObject")
	ErrSNMPNoSuchInstance       = errors.New("SNMP NoSuchInstance")
	ErrSNMPEndOfMibView         = errors.New("SNMP EndOfMibView")
	ErrSNMPEndOfContents        = errors.New("SNMP EndOfContents")
	ErrSNMPUnknownType          = errors.New("SNMP UnknownType")
	ErrUnsupportedSNMPType      = errors.New("unsupported SNMP type")

	// Collector error types.

	ErrNoOIDConfig         = errors.New("no configuration found for OID")
	ErrCollectorStopped    = errors.New("collector stopped")
	ErrUnsupportedDataType = errors.New("unsupported data type")
	ErrInvalidCounterType  = errors.New("expected uint64 for counter")
	ErrInvalidGaugeType    = errors.New("unexpected type for gauge")
	ErrInvalidBooleanType  = errors.New("unexpected type for boolean")
	ErrInvalidBytesType    = errors.New("expected uint64 for bytes")
	ErrInvalidStringType   = errors.New("unexpected type for string")

	// Aggregator error types.
	errUnsupportedAggregateType = errors.New("unsupported aggregate type")
	errNoDataFound              = errors.New("no data found for OID")
	errNoDataPointsInterval     = errors.New("no data points in interval for OID")
	errNoPointsAggregate        = errors.New("no points to aggregate")
)
