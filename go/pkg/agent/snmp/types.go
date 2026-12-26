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

// Package snmp pkg/agent/snmp/types.go
package snmp

import (
	"context"
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

// Interval represents a time interval for data aggregation.
type Interval string

const (
	// Minute represents a one-minute aggregation interval.
	Minute Interval = "minute"
	Hour   Interval = "hour"
	Day    Interval = "day"
)

// SNMPCollector implements the Collector interface.
// SNMPCollector implements the Collector interface for SNMP data collection.
type SNMPCollector struct {
	target                  *Target
	client                  SNMPClient
	sessions                sessionSlots
	dataChan                chan DataPoint
	done                    chan struct{}
	closeOnce               sync.Once
	mu                      sync.RWMutex
	status                  TargetStatus
	interfaceSpeeds         map[int]interfaceSpeedEntry
	lastSpeedProbeAt        time.Time
	hasSysUpTime            bool
	lastSysUpTime           uint32
	sysUpTimeAnchor         int64
	sysUpTimeReset          bool
	sysUpTimeObserved       bool
	sysUpTimeProbeAfter     time.Time
	discontinuityTimes      map[int]uint32
	discontinuityResets     map[int]bool
	discontinuityObserved   map[int]bool
	discontinuityProbeAfter time.Time
	hcFallbackAfter         map[string]time.Time
	bufferPool              *sync.Pool
	logger                  logger.Logger
}

type interfaceSpeedEntry struct {
	highSpeedBps uint64
	speedBps     uint64
}

// SNMPVersion represents supported SNMP versions.
// SNMPVersion represents the supported SNMP protocol versions.
type SNMPVersion string

const (
	// Version1 represents SNMP version 1.
	Version1  SNMPVersion = "v1"
	Version2c SNMPVersion = "v2c"
	Version3  SNMPVersion = "v3"
)

// DataType represents the type of data being collected.
type DataType string

const (
	// TypeCounter represents a monotonically increasing counter value.
	TypeCounter DataType = "counter"
	TypeGauge   DataType = "gauge"
	TypeBoolean DataType = "boolean"
	TypeBytes   DataType = "bytes"
	TypeString  DataType = "string"
	TypeFloat   DataType = "float"
)

// Duration is a wrapper for time.Duration that implements JSON marshaling.
type Duration time.Duration

// UnmarshalJSON implements the json.Unmarshaler interface for Duration.
func (d *Duration) UnmarshalJSON(b []byte) error {
	var v interface{}

	if err := json.Unmarshal(b, &v); err != nil {
		return err
	}

	switch value := v.(type) {
	case float64:
		*d = Duration(time.Duration(value))

		return nil
	case string:
		tmp, err := time.ParseDuration(value)
		if err != nil {
			return err
		}

		*d = Duration(tmp)

		return nil
	default:
		return errInvalidDuration
	}
}

// DataPoint represents a single collected data point.
type DataPoint struct {
	OIDName                    string      `json:"oid_name"`
	OID                        string      `json:"oid,omitempty"`
	OIDIndex                   string      `json:"oid_index,omitempty"`
	Value                      interface{} `json:"value"`
	RawValue                   interface{} `json:"raw_value,omitempty"`
	Timestamp                  time.Time   `json:"timestamp"`
	DataType                   DataType    `json:"data_type"`
	Scale                      float64     `json:"scale"`
	Delta                      bool        `json:"delta"`
	Kind                       string      `json:"kind,omitempty"`
	Temporality                string      `json:"temporality,omitempty"`
	IsMonotonic                bool        `json:"is_monotonic,omitempty"`
	CounterWidth               int         `json:"counter_width,omitempty"`
	MaxCounterRatePerSecond    float64     `json:"max_counter_rate_per_second,omitempty"`
	ResetAnchor                string      `json:"reset_anchor,omitempty"`
	SysUpTime                  *uint32     `json:"sys_up_time,omitempty"`
	IfCounterDiscontinuityTime *uint32     `json:"if_counter_discontinuity_time,omitempty"`
	// Error is the poll failure a TargetAvailableMetric point reports, whole.
	Error string `json:"error,omitempty"`
}

// CounterValue preserves SNMP counter wire width alongside the numeric value.
type CounterValue struct {
	Value uint64
	Width int
}

// SecurityLevel represents SNMPv3 security levels.
type SecurityLevel string

const (
	// SecurityLevelNoAuthNoPriv represents no authentication and no privacy.
	SecurityLevelNoAuthNoPriv SecurityLevel = "noAuthNoPriv"
	// SecurityLevelAuthNoPriv represents authentication without privacy.
	SecurityLevelAuthNoPriv SecurityLevel = "authNoPriv"
	// SecurityLevelAuthPriv represents authentication with privacy.
	SecurityLevelAuthPriv SecurityLevel = "authPriv"
)

// AuthProtocol represents SNMPv3 authentication protocols.
type AuthProtocol string

const (
	// AuthProtocolMD5 represents MD5 authentication.
	AuthProtocolMD5 AuthProtocol = "MD5"
	// AuthProtocolSHA represents SHA authentication.
	AuthProtocolSHA AuthProtocol = "SHA"
	// AuthProtocolSHA224 represents SHA-224 authentication.
	AuthProtocolSHA224 AuthProtocol = "SHA224"
	// AuthProtocolSHA256 represents SHA-256 authentication.
	AuthProtocolSHA256 AuthProtocol = "SHA256"
	// AuthProtocolSHA384 represents SHA-384 authentication.
	AuthProtocolSHA384 AuthProtocol = "SHA384"
	// AuthProtocolSHA512 represents SHA-512 authentication.
	AuthProtocolSHA512 AuthProtocol = "SHA512"
)

// PrivProtocol represents SNMPv3 privacy protocols.
type PrivProtocol string

const (
	// PrivProtocolDES represents DES privacy.
	PrivProtocolDES PrivProtocol = "DES"
	// PrivProtocolAES represents AES-128 privacy.
	PrivProtocolAES PrivProtocol = "AES"
	// PrivProtocolAES192 represents AES-192 privacy.
	PrivProtocolAES192 PrivProtocol = "AES192"
	// PrivProtocolAES256 represents AES-256 privacy.
	PrivProtocolAES256 PrivProtocol = "AES256"
	// PrivProtocolAES192C represents AES-192 privacy with the Cisco (Reeder)
	// key extension. It is not interchangeable with PrivProtocolAES192: the
	// two localize the privacy key differently, so a device configured for one
	// cannot decrypt the other.
	PrivProtocolAES192C PrivProtocol = "AES-192-C"
	// PrivProtocolAES256C represents AES-256 privacy with the Cisco (Reeder)
	// key extension. See PrivProtocolAES192C.
	PrivProtocolAES256C PrivProtocol = "AES-256-C"
)

// V3Auth represents SNMPv3 authentication parameters.
type V3Auth struct {
	Username      string        `json:"username"`
	SecurityLevel SecurityLevel `json:"security_level"`
	AuthProtocol  AuthProtocol  `json:"auth_protocol,omitempty"`
	AuthPassword  string        `json:"auth_password,omitempty" sensitive:"true"`
	PrivProtocol  PrivProtocol  `json:"priv_protocol,omitempty"`
	PrivPassword  string        `json:"priv_password,omitempty" sensitive:"true"`
}

// Target represents a device to monitor via SNMP.
type Target struct {
	ID        string      `json:"id,omitempty"`
	Name      string      `json:"name"`
	Host      string      `json:"host"`
	Port      uint16      `json:"port"`
	Community string      `json:"community" sensitive:"true"`
	Version   SNMPVersion `json:"version"`
	V3Auth    *V3Auth     `json:"v3_auth,omitempty"`
	Interval  Duration    `json:"interval"`
	Timeout   Duration    `json:"timeout"`
	Retries   int         `json:"retries"`
	OIDs      []OIDConfig `json:"oids"`
	MaxPoints int         `json:"max_points"`
}

// OIDMode represents how an OID is retrieved from a target.
type OIDMode string

const (
	// ModeGet retrieves a single scalar instance with an SNMP GET. This is the
	// default, so an OID config that omits the mode keeps its previous behavior.
	ModeGet OIDMode = "get"
	// ModeWalk walks the subtree rooted at the OID and emits one data point per
	// discovered row - required for tables, whose row indices are not known
	// ahead of time and shift between polls.
	ModeWalk OIDMode = "walk"
)

// OIDConfig represents an OID to monitor.
type OIDConfig struct {
	OID         string   `json:"oid"`
	Name        string   `json:"name"`
	DataType    DataType `json:"type"`
	Scale       float64  `json:"scale,omitempty"`        // For scaling values (e.g., bytes to megabytes)
	Delta       bool     `json:"delta,omitempty"`        // Calculate change between samples
	Mode        OIDMode  `json:"mode,omitempty"`         // Empty or "get" (default) polls a scalar; "walk" walks the subtree
	MaxRows     int      `json:"max_rows,omitempty"`     // Walk only: row cap, defaults to defaultWalkMaxRows
	WalkTimeout Duration `json:"walk_timeout,omitempty"` // Walk only: wall-clock bound, defaults to defaultWalkTimeout
}

// IsWalk reports whether the OID is collected by walking its subtree.
func (o *OIDConfig) IsWalk() bool {
	return o.Mode == ModeWalk
}

// WalkResult is a single row discovered while walking an OID subtree.
// Index is the OID suffix below the walked root, which identifies the table row
// a value belongs to - rows sharing an index across parallel column subtrees are
// the same logical row.
type WalkResult struct {
	OID   string      `json:"oid"`
	Index string      `json:"index"`
	Value interface{} `json:"value"`
}

// SNMPService implements both the Service interface and proto.AgentServiceServer.
//
// mu guards the set of targets only. Collected points never take it: each
// target's results go straight into that target's own aggregator, so a drain
// or a status read never stalls polling.
type SNMPService struct {
	proto.UnimplementedAgentServiceServer
	targets           map[string]*targetRuntime
	config            *SNMPConfig
	mu                sync.RWMutex
	done              chan struct{}
	serviceCtx        context.Context
	cancel            context.CancelFunc
	collectorFactory  CollectorFactory
	aggregatorFactory AggregatorFactory
	logger            logger.Logger
	// lastDrainSize is the number of series the previous DrainMetrics
	// returned, used to size the next result instead of growing it.
	lastDrainSize atomic.Int64
}

// targetRuntime is the running state of one target.
type targetRuntime struct {
	target     *Target
	collector  Collector          // nil when the target failed to start
	aggregator Aggregator         // nil when the target failed to start
	startErr   string             // why the target failed to start
	cancel     context.CancelFunc // ends the target's collector and result processing; nil when it failed to start

	mu       sync.Mutex
	hostName string // the target's sysName once polled, else its configured name
}

// OIDStatus represents the current status of an OID.
type OIDStatus struct {
	LastValue   interface{} `json:"last_value"`
	LastUpdate  time.Time   `json:"last_update"`
	ResetAnchor string      `json:"reset_anchor,omitempty"`
	ErrorCount  int         `json:"error_count"`
	LastError   string      `json:"last_error,omitempty"`
}

// TargetStatus represents the current status of an SNMP target.
type TargetStatus struct {
	Available bool                 `json:"available"`
	LastPoll  time.Time            `json:"last_poll"`
	OIDStatus map[string]OIDStatus `json:"oid_status"`
	Error     string               `json:"error,omitempty"`
	HostIP    string               `json:"host_ip"`   // IP address for device registration
	HostName  string               `json:"host_name"` // Target name for display
	Target    *Target              `json:"-"`
}

// DataFilter defines criteria for querying stored data.
type DataFilter struct {
	OIDName   string
	StartTime time.Time
	EndTime   time.Time
	Limit     int
}
