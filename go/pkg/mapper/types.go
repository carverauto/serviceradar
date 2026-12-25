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

package mapper

import (
	"context"
	"encoding/json"
	"fmt"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/go/pkg/models"
)

// DiscoveryEngine implements the Engine interface using SNMP.
type DiscoveryEngine struct {
	config        *Config
	activeJobs    map[string]*DiscoveryJob
	completedJobs map[string]*DiscoveryResults
	mu            sync.RWMutex
	jobChan       chan *DiscoveryJob
	workers       int
	publisher     Publisher
	done          chan struct{}
	wg            sync.WaitGroup
	schedulers    map[string]*time.Ticker
	logger        logger.Logger
	hostProber    HostProber
	sysInfoHealth snmpSysInfoHealth
}

// HostProber provides advisory host reachability checks for worker scheduling.
type HostProber interface {
	Probe(ctx context.Context, host string) error
	Close() error
}

// DiscoveryType identifies the type of discovery to perform.
type DiscoveryType string

const (
	// DiscoveryTypeFull performs comprehensive device discovery including all data.
	DiscoveryTypeFull DiscoveryType = "full"
	// DiscoveryTypeBasic performs basic device discovery without detailed topology.
	DiscoveryTypeBasic DiscoveryType = "basic"
	// DiscoveryTypeInterfaces discovers network interfaces for devices.
	DiscoveryTypeInterfaces DiscoveryType = "interfaces"
	// DiscoveryTypeTopology discovers network topology relationships between devices.
	DiscoveryTypeTopology DiscoveryType = "topology"
)

// SNMPVersion represents the SNMP protocol version.
type SNMPVersion string

const (
	// SNMPVersion1 represents SNMP protocol version 1.
	SNMPVersion1 SNMPVersion = "v1"
	// SNMPVersion2c represents SNMP protocol version 2c.
	SNMPVersion2c SNMPVersion = "v2c"
	// SNMPVersion3 represents SNMP protocol version 3.
	SNMPVersion3 SNMPVersion = "v3"
)

// DiscoveryParams contains parameters for a discovery operation.
type DiscoveryParams struct {
	Seeds       []string          // IP addresses or CIDR ranges to scan
	Type        DiscoveryType     // Type of discovery to perform
	Mode        string            // Discovery mode (e.g., "snmp", "hybrid")
	Credentials *SNMPCredentials  // SNMP credentials to use
	Options     map[string]string // Additional discovery options
	Concurrency int               // Maximum number of concurrent operations
	Timeout     time.Duration     // Timeout for each operation
	Retries     int               // Number of retries for failed operations
	AgentID     string            // ID of the agent performing discovery
	GatewayID   string            // ID of the gateway initiating discovery
}

// SNMPCredentials contains information needed to authenticate with SNMP devices.
type SNMPCredentials struct {
	Version         SNMPVersion                 `json:"version"`
	Community       string                      `json:"community" sensitive:"true"`
	Username        string                      `json:"username"`
	SecurityLevel   string                      `json:"security_level"`
	AuthProtocol    string                      `json:"auth_protocol"`
	AuthPassword    string                      `json:"auth_password" sensitive:"true"`
	PrivacyProtocol string                      `json:"privacy_protocol"`
	PrivacyPassword string                      `json:"privacy_password" sensitive:"true"`
	TargetSpecific  map[string]*SNMPCredentials `json:"target_specific,omitempty"`
	// VLANCommunityIndexing opts a v1/v2c credential into per-VLAN indexed
	// community bridge walks (community@vlan). The gRPC SNMPCredentials proto
	// has no equivalent field, so gRPC-initiated jobs always default to false.
	VLANCommunityIndexing bool `json:"vlan_community_indexing"`
}

// DiscoveryStatusType describes the current state of a discovery job.
type DiscoveryStatusType string

const (
	// DiscoveryStatusUnknown indicates the discovery status is not determined.
	DiscoveryStatusUnknown DiscoveryStatusType = "unknown"
	// DiscoveryStatusPending indicates the discovery job is queued but not started.
	DiscoveryStatusPending DiscoveryStatusType = "pending"
	// DiscoveryStatusRunning indicates the discovery job is currently executing.
	DiscoveryStatusRunning DiscoveryStatusType = "running"
	// DiscoveryStatusCompleted indicates the discovery job finished successfully.
	DiscoveryStatusCompleted DiscoveryStatusType = "completed"
	// DiscoveryStatusFailed indicates the discovery job encountered an error.
	DiscoveryStatusFailed DiscoveryStatusType = "failed"
	// DiscoverStatusCanceled indicates the discovery job was canceled.
	DiscoverStatusCanceled DiscoveryStatusType = "canceled"
)

// DiscoveryStatus contains the current status of a discovery operation
type DiscoveryStatus struct {
	DiscoveryID      string              // Unique ID for this discovery job
	Status           DiscoveryStatusType // Current status
	Progress         float64             // Progress percentage (0-100)
	StartTime        time.Time           // When the discovery started
	EndTime          time.Time           // When the discovery completed (if finished)
	Error            string              // Error message (if any)
	DevicesFound     int                 // Number of devices found
	InterfacesFound  int                 // Number of interfaces found
	TopologyLinks    int                 // Number of topology links found
	EstimatedSeconds int                 // Estimated remaining seconds
}

// DiscoveryJob represents a running discovery operation.
type DiscoveryJob struct {
	ID                       string
	Params                   *DiscoveryParams
	Status                   *DiscoveryStatus
	Results                  *DiscoveryResults
	ctx                      context.Context
	cancelFunc               context.CancelFunc
	scanQueue                []string
	mu                       sync.RWMutex
	uniFiSiteCache           map[string][]UniFiSite         // Key: baseURL, Value: list of sites
	deviceMap                map[string]*DeviceInterfaceMap // DeviceID -> DeviceInterfaceMap
	interfaceMap             map[string]*DiscoveredInterface
	portNames                *portNames // Immutable snapshot of device and interface claims.
	observedNeighborIPsByMAC map[string]map[string]observedNeighborIPState
	observedJoinContexts     map[string]*observedJoinContext // Key: targetIP; inputs for the end-of-stage join reconcile
	identityReconciled       bool
	interfacesPublished      bool
	runReportPublished       bool
	sysInfoSkipped           map[string]struct{}           // targets whose repeated sysinfo failure ends polling for this run
	targetSNMPOutcomes       map[string]*targetSNMPOutcome // Key: target IP
	controllerOutcomeOrder   []string                      // Insertion-ordered controller keys
	controllerOutcomes       map[string]*controllerOutcome // Key: kind|name|url
}

type targetSNMPOutcome struct {
	sysInfoOK     bool
	interfacesOK  bool
	sysInfoErr    string
	interfacesErr string
}

type controllerOutcome struct {
	kind    string
	label   string
	failed  bool
	lastErr string
}

// RunReport summarizes the final outcome and counts of one discovery run.
type RunReport struct {
	JobID             string `json:"mapper_job_id"`
	JobName           string `json:"mapper_job_name,omitempty"`
	DiscoveryID       string `json:"discovery_id"`
	TriggerSource     string `json:"trigger_source,omitempty"`
	Status            string `json:"status"`
	Error             string `json:"error,omitempty"`
	InterfaceCount    int    `json:"interface_count"`
	DeviceCount       int    `json:"device_count"`
	TopologyLinkCount int    `json:"topology_link_count"`
	TotalSeeds        int    `json:"total_seeds"`
	FailedSeeds       int    `json:"failed_seeds"`
	TotalControllers  int    `json:"total_controllers"`
	FailedControllers int    `json:"failed_controllers"`
	CompletedAt       string `json:"completed_at"`
}

// DiscoveryResults contains the results of a discovery operation.
type DiscoveryResults struct {
	DiscoveryID   string
	Status        *DiscoveryStatus
	Devices       []*DiscoveredDevice
	Interfaces    []*DiscoveredInterface
	TopologyLinks []*TopologyLink
	Contract      DiscoveryContract
}

// DiscoveryStage identifies the current phase of the staged discovery pipeline.
type DiscoveryStage string

const (
	DiscoveryStagePrepare  DiscoveryStage = "prepare"
	DiscoveryStageIdentity DiscoveryStage = "identity"
	DiscoveryStageEnrich   DiscoveryStage = "enrichment"
	DiscoveryStageTopology DiscoveryStage = "topology"
	DiscoveryStageFinalize DiscoveryStage = "finalize"
)

// DiscoveryStageStatus describes lifecycle state for a stage transition record.
type DiscoveryStageStatus string

const (
	DiscoveryStageStatusStarted   DiscoveryStageStatus = "started"
	DiscoveryStageStatusCompleted DiscoveryStageStatus = "completed"
	DiscoveryStageStatusFailed    DiscoveryStageStatus = "failed"
	DiscoveryStageStatusCanceled  DiscoveryStageStatus = "canceled"
)

// DiscoveryStageTransition captures a typed stage transition event.
type DiscoveryStageTransition struct {
	Stage     DiscoveryStage
	Status    DiscoveryStageStatus
	Timestamp time.Time
	Message   string
}

// DiscoveryContract captures typed, cross-service discovery metadata.
type DiscoveryContract struct {
	AgentID          string
	GatewayID        string
	ScheduledJobName string
	StageTransitions []DiscoveryStageTransition
	ProbeSummary     DiscoveryProbeSummary
	TopologyContract string
	ParseDiagnostics DiscoveryParseDiagnostics
	DebugBundle      DiscoveryDebugBundle
}

// DiscoveryProbeSummary tracks host probe behavior with typed counters.
type DiscoveryProbeSummary struct {
	Attempts int
	Failures int
}

// DiscoveryParseDiagnostics tracks source-shape drift and parser quality signals.
type DiscoveryParseDiagnostics struct {
	ParseFailures     map[string]int
	UnknownTopLevel   map[string]int
	ParserMismatches  map[string]int
	LastFailureByType map[string]string
}

// DiscoveryDebugBundle captures debug export metadata for a discovery job.
type DiscoveryDebugBundle struct {
	Enabled        bool
	ExportPath     string
	ExportedAtUnix int64
	DeviceCount    int
	InterfaceCount int
	TopologyCount  int
	Error          string
}

// DiscoveredDevice represents a discovered network device.
type DiscoveredDevice struct {
	DeviceID        string // Unique identifier for the device (agentID:gatewayID:deviceIP)
	IP              string
	MAC             string
	Hostname        string
	SysName         string
	SysDescr        string
	SysObjectID     string
	SysContact      string
	SysLocation     string
	IPForwarding    int32
	BridgeBaseMAC   string
	SNMPFingerprint *SNMPFingerprint
	Uptime          int64
	Metadata        map[string]string
	FirstSeen       time.Time
	LastSeen        time.Time
}

// SNMPFingerprint captures normalized SNMP evidence for enrichment and identity processing.
type SNMPFingerprint struct {
	System           *SNMPSystemFingerprint
	Bridge           *SNMPBridgeFingerprint
	VLAN             *SNMPVLANFingerprint
	InterfaceSummary *SNMPInterfaceSummaryFingerprint
	ExtractionErrors map[string]string
}

// SNMPSystemFingerprint stores standard system-level identity fields.
type SNMPSystemFingerprint struct {
	SysName      string
	SysDescr     string
	SysObjectID  string
	SysContact   string
	SysLocation  string
	IPForwarding int32
}

// SNMPBridgeFingerprint stores bridge-level identity fields.
type SNMPBridgeFingerprint struct {
	BridgeBaseMAC          string
	BridgePortCount        int32
	STPForwardingPortCount int32
}

// SNMPPVIDCount stores a single PVID histogram entry.
type SNMPPVIDCount struct {
	PVID  int32
	Count int32
}

// SNMPVLANPortEvidence stores per-VLAN port membership evidence.
type SNMPVLANPortEvidence struct {
	VLANID           int32
	EgressPortsHex   string
	UntaggedPortsHex string
}

// SNMPVLANFingerprint stores VLAN-related evidence.
type SNMPVLANFingerprint struct {
	VLANIDsSeen      []int32
	PVIDDistribution []SNMPPVIDCount
	PortEvidence     []SNMPVLANPortEvidence
}

// SNMPInterfaceTypeCount stores a count for one ifType value.
type SNMPInterfaceTypeCount struct {
	IfType int32
	Count  int32
}

// SNMPInterfaceSummaryFingerprint stores interface-level summary signals.
type SNMPInterfaceSummaryFingerprint struct {
	InterfaceCount        int32
	IfTypeCounts          []SNMPInterfaceTypeCount
	BridgeLikeNameCount   int32
	WirelessLikeNameCount int32
}

// InterfaceMetric represents an available SNMP metric for an interface.
type InterfaceMetric struct {
	Name          string `json:"name"`           // Human-readable metric name (e.g., "ifInOctets")
	OID           string `json:"oid"`            // SNMP OID in dotted notation
	DataType      string `json:"data_type"`      // Data type: "counter" or "gauge"
	Supports64Bit bool   `json:"supports_64bit"` // Whether 64-bit (HC) counter is available
	OID64Bit      string `json:"oid_64bit"`      // 64-bit OID if supports_64bit is true
	Category      string `json:"category"`       // Category for visualization: "traffic", "errors", "packets", "environmental", "status"
	Unit          string `json:"unit"`           // Unit of measurement: "bytes", "packets", "errors", "celsius", "rpm", "percent", "watts"
}

// DiscoveredInterface represents a discovered network interface.
type DiscoveredInterface struct {
	nameRank         portNameRank
	DeviceIP         string
	DeviceID         string
	IfIndex          int32
	IfName           string
	IfDescr          string
	IfAlias          string
	IfSpeed          uint64
	IfPhysAddress    string
	IPAddresses      []string
	IfAdminStatus    int32
	IfOperStatus     int32
	IfType           int32
	Metadata         map[string]string
	AvailableMetrics []InterfaceMetric // Available SNMP metrics for this interface
}

// TopologyLink represents a discovered link between two devices
type TopologyLink struct {
	Protocol           string
	LocalDeviceIP      string
	LocalDeviceID      string
	LocalIfIndex       int32
	LocalIfName        string
	inferredIfName     bool
	NeighborChassisID  string
	literalChassisID   bool
	NeighborPortID     string
	literalPortID      bool
	NeighborPortDescr  string
	NeighborSystemName string
	NeighborMgmtAddr   string
	NeighborIdentity   *TopologyNeighborIdentity
	Metadata           map[string]string
	Observation        *TopologyObservationV2
}

// TopologyObservationV2 is the typed mapper evidence envelope for topology.
type TopologyObservationV2 struct {
	ContractVersion string                        `json:"contract_version"`
	ObservationType string                        `json:"observation_type"`
	SourceProtocol  string                        `json:"source_protocol"`
	SourceAdapter   string                        `json:"source_adapter"`
	EvidenceClass   string                        `json:"evidence_class"`
	ConfidenceTier  string                        `json:"confidence_tier"`
	ObservedAtUnix  int64                         `json:"observed_at_unix"`
	DiscoveryID     string                        `json:"discovery_id"`
	SourceEndpoint  TopologyObservationEndpointV2 `json:"source_endpoint"`
	TargetEndpoint  TopologyObservationEndpointV2 `json:"target_endpoint"`
	RawAttributes   map[string]string             `json:"raw_attributes,omitempty"`
}

// TopologyObservationEndpointV2 captures immutable endpoint identity fields.
type TopologyObservationEndpointV2 struct {
	UID      string `json:"uid,omitempty"`
	DeviceID string `json:"device_id,omitempty"`
	IP       string `json:"ip,omitempty"`
	IfIndex  int32  `json:"if_index,omitempty"`
	IfName   string `json:"if_name,omitempty"`
	MAC      string `json:"mac,omitempty"`
	PortID   string `json:"port_id,omitempty"`
	SysName  string `json:"sys_name,omitempty"`
}

// TopologyNeighborIdentity stores canonical neighbor identity evidence.
type TopologyNeighborIdentity struct {
	ManagementIP string
	DeviceID     string
	ChassisID    string
	PortID       string
	PortDescr    string
	SystemName   string
}

// SNMPCredentialConfig represents SNMP credentials for specific target IP ranges.
type SNMPCredentialConfig struct {
	Targets         []string    `json:"targets"`                    // IP addresses or CIDR ranges
	Version         SNMPVersion `json:"version"`                    // SNMP version (v1, v2c, v3)
	Community       string      `json:"community" sensitive:"true"` // Community string for v1/v2c
	Username        string      `json:"username"`                   // Username for v3
	SecurityLevel   string      `json:"security_level"`
	AuthProtocol    string      `json:"auth_protocol"`
	AuthPassword    string      `json:"auth_password" sensitive:"true"`
	PrivacyProtocol string      `json:"privacy_protocol"`
	PrivacyPassword string      `json:"privacy_password" sensitive:"true"`
	// VLANCommunityIndexing opts a v1/v2c credential into per-VLAN indexed
	// community bridge walks (community@vlan). Defaults to false.
	VLANCommunityIndexing bool `json:"vlan_community_indexing"`
}

// ScheduledJob represents a scheduled discovery job configuration
type ScheduledJob struct {
	Name          string            `json:"name"`
	Interval      string            `json:"interval"`
	Enabled       bool              `json:"enabled"`
	Seeds         []string          `json:"seeds"`
	Type          string            `json:"type"`
	DiscoveryMode string            `json:"discovery_mode,omitempty"`
	Credentials   SNMPCredentials   `json:"credentials"`
	Concurrency   int               `json:"concurrency"`
	Timeout       string            `json:"timeout"`
	Retries       int               `json:"retries"`
	Options       map[string]string `json:"options"`
}

// Config defines the configuration settings for the mapper service.
type Config struct {
	Workers            int                        `json:"workers"`
	Timeout            time.Duration              `json:"timeout"`
	Retries            int                        `json:"retries"`
	MaxActiveJobs      int                        `json:"max_active_jobs"`
	ResultRetention    time.Duration              `json:"result_retention"`
	DefaultCredentials SNMPCredentials            `json:"default_credentials"`
	OIDs               map[DiscoveryType][]string `json:"oids"`
	StreamConfig       StreamConfig               `json:"stream_config"`
	Credentials        []SNMPCredentialConfig     `json:"credentials"`
	Seeds              []string                   `json:"seeds"`
	Security           *models.SecurityConfig     `json:"security"`
	MikroTikAPIs       []MikroTikAPIConfig        `json:"mikrotik_apis"`
	ProxmoxAPIs        []ProxmoxAPIConfig         `json:"proxmox_apis"`
	UniFiAPIs          []UniFiAPIConfig           `json:"unifi_apis"`
	ScheduledJobs      []*ScheduledJob            `json:"scheduled_jobs"`
	Logging            *logger.Config             `json:"logging"`
}

// UniFiAPIConfig contains configuration for connecting to a UniFi controller API.
type UniFiAPIConfig struct {
	BaseURL            string `json:"base_url"`
	APIKey             string `json:"api_key" sensitive:"true"`
	Name               string `json:"name"`                           // Optional name for identifying the controller
	InsecureSkipVerify bool   `json:"insecure_skip_verify,omitempty"` // Skip TLS verification
}

// MikroTikAPIConfig contains configuration for connecting to a RouterOS REST API endpoint.
type MikroTikAPIConfig struct {
	BaseURL            string `json:"base_url"`
	Username           string `json:"username"`
	Password           string `json:"password" sensitive:"true"`
	Name               string `json:"name"`                           // Optional name for identifying the endpoint
	InsecureSkipVerify bool   `json:"insecure_skip_verify,omitempty"` // Skip TLS verification
}

// ProxmoxAPIConfig contains configuration for connecting to a Proxmox VE API endpoint.
type ProxmoxAPIConfig struct {
	BaseURL            string `json:"base_url"`
	TokenID            string `json:"token_id"`
	TokenSecret        string `json:"token_secret" sensitive:"true"`
	Username           string `json:"username"`
	Password           string `json:"password" sensitive:"true"`
	Realm              string `json:"realm"`
	Name               string `json:"name"`                           // Optional name for identifying the endpoint
	InsecureSkipVerify bool   `json:"insecure_skip_verify,omitempty"` // Skip TLS verification
}

// UnmarshalJSON provides custom JSON unmarshaling for Config with validation and defaults.
func (c *Config) UnmarshalJSON(data []byte) error {
	type Alias Config

	aux := &struct {
		Timeout         string `json:"timeout"`
		ResultRetention string `json:"result_retention"`
		StreamConfig    struct {
			DeviceStream         string `json:"device_stream"`
			InterfaceStream      string `json:"interface_stream"`
			TopologyStream       string `json:"topology_stream"`
			AgentID              string `json:"agent_id"`
			GatewayID            string `json:"gateway_id"`
			Partition            string `json:"partition"`
			PublishBatchSize     int    `json:"publish_batch_size"`
			PublishRetries       int    `json:"publish_retries"`
			PublishRetryInterval string `json:"publish_retry_interval"`
		} `json:"stream_config"`
		ScheduledJobs []struct {
			Name          string            `json:"name"`
			Interval      string            `json:"interval"`
			Enabled       bool              `json:"enabled"`
			Seeds         []string          `json:"seeds"`
			Type          string            `json:"type"`
			DiscoveryMode string            `json:"discovery_mode,omitempty"`
			Credentials   SNMPCredentials   `json:"credentials"`
			Concurrency   int               `json:"concurrency"`
			Timeout       string            `json:"timeout"`
			Retries       int               `json:"retries"`
			Options       map[string]string `json:"options"`
		} `json:"scheduled_jobs"`
		*Alias
	}{
		Alias: (*Alias)(c),
	}

	if err := json.Unmarshal(data, aux); err != nil {
		return err
	}

	// Parse Timeout
	if aux.Timeout != "" {
		duration, err := time.ParseDuration(aux.Timeout)
		if err != nil {
			return fmt.Errorf("invalid timeout format: %w", err)
		}

		c.Timeout = duration
	}

	// Parse ResultRetention
	if aux.ResultRetention != "" {
		duration, err := time.ParseDuration(aux.ResultRetention)
		if err != nil {
			return fmt.Errorf("invalid result_retention format: %w", err)
		}

		c.ResultRetention = duration
	}

	// Parse StreamConfig.PublishRetryInterval
	if aux.StreamConfig.PublishRetryInterval != "" {
		duration, err := time.ParseDuration(aux.StreamConfig.PublishRetryInterval)
		if err != nil {
			return fmt.Errorf("invalid publish_retry_interval format: %w", err)
		}

		c.StreamConfig.PublishRetryInterval = duration
	}

	// Parse ScheduledJobs
	c.ScheduledJobs = make([]*ScheduledJob, len(aux.ScheduledJobs))
	for i := 0; i < len(aux.ScheduledJobs); i++ {
		c.ScheduledJobs[i] = &ScheduledJob{
			Name:          aux.ScheduledJobs[i].Name,
			Interval:      aux.ScheduledJobs[i].Interval,
			Enabled:       aux.ScheduledJobs[i].Enabled,
			Seeds:         aux.ScheduledJobs[i].Seeds,
			Type:          aux.ScheduledJobs[i].Type,
			DiscoveryMode: aux.ScheduledJobs[i].DiscoveryMode,
			Credentials:   aux.ScheduledJobs[i].Credentials,
			Concurrency:   aux.ScheduledJobs[i].Concurrency,
			Retries:       aux.ScheduledJobs[i].Retries,
			Options:       aux.ScheduledJobs[i].Options,
		}

		if aux.ScheduledJobs[i].Timeout != "" {
			c.ScheduledJobs[i].Timeout = aux.ScheduledJobs[i].Timeout
		}
	}

	return nil
}

// StreamConfig contains configuration for data publishing streams
type StreamConfig struct {
	DeviceStream         string
	InterfaceStream      string
	TopologyStream       string
	AgentID              string
	GatewayID            string
	Partition            string
	PublishBatchSize     int
	PublishRetries       int
	PublishRetryInterval time.Duration
}

// DeviceInterfaceMap represents a consolidated view of a device with all its interfaces and associated network identifiers.
type DeviceInterfaceMap struct {
	DeviceID   string              // Primary DeviceID (based on primary MAC)
	MACs       map[string]struct{} // All MACs associated with this device
	IPs        map[string]struct{} // All IPs associated with this device
	SysName    string              // System name (from SNMP or UniFi)
	Interfaces []*DiscoveredInterface
}
