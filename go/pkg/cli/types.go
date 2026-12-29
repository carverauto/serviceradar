package cli

import (
	"encoding/json"

	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/lipgloss"
)

// CmdConfig holds parsed command-line configuration.
type CmdConfig struct {
	Help            bool
	SubCmd          string
	EdgeCommand     string
	ConfigFile      string
	AdminHash       string
	DBPasswordFile  string
	GatewayFile     string
	Action          string
	Agent           string
	ServiceType     string
	ServiceName     string
	ServiceDetails  string
	ServicePort     int32
	EnableAllOnInit bool
	Args            []string
	IPS             string
	CertDir         string
	AddIPs          bool
	NonInteractive  bool
	Components      []string
	// JWT key generation
	JWTKeyBits                 int
	JWTKeyID                   string
	JWTForce                   bool
	CoreAPIURL                 string
	APIKey                     string
	BearerToken                string
	JoinTokenTTLSeconds        int
	EdgePackageID              string
	EdgePackageDownloadToken   string
	EdgePackageOutput          string
	EdgePackageReason          string
	EdgePackageAction          string
	EdgePackageFormat          string
	EdgePackageLabel           string
	EdgePackageComponentID     string
	EdgePackageComponentType   string
	EdgePackageParentType      string
	EdgePackageParentID        string
	EdgePackageGatewayID       string
	EdgePackageSite            string
	EdgePackageSelectors       []string
	EdgePackageMetadata        string
	EdgePackageMetadataMap     map[string]string
	EdgePackageNotes           string
	EdgePackageCheckerKind     string
	EdgePackageCheckerConfig   string
	EdgePackageDataSvc         string
	EdgePackageLimit           int
	EdgePackageStatuses        []string
	EdgePackageTypes           []string
	EdgePackageComponentFilter string
	EdgePackageParentFilter    string
	EdgePackageGatewayFilter   string
	EdgeOutputFormat           string
	EdgePackageReissueToken    bool
	EdgeJoinTTLSeconds         int
	EdgeDownloadTTLSeconds     int
	EnrollToken                string
	EnrollCollectorBundle      string
	EnrollCoreURL              string
	EnrollHostIP               string
	EnrollConfigPath           string
	EnrollConfigDir            string
	EnrollConfigDirSet         bool
	EnrollConfigFile           string
	EnrollCertDir              string
	EnrollCredsDir             string
	EnrollForce                bool
	EnrollCAFile               string
	// Collector / gNMI pool enrollment and attested CSR configuration
	Collector            *CollectorConfig
	CollectorCommand     string
	CollectorType        string
	GNMIPoolID           string
	GNMIReplicaID        string
	GNMITargetNATS       string
	GNMIEdgeSite         string
	GNMINATSURL          string
	GNMIHAPair           bool
	GNMIReplicas         int
	GNMIReplicasExplicit bool
	GNMIDesiredBucket    string
	GNMILeaseBucket      string
	GNMIPartition        string
	GNMIOutputFormat     string
	// NATS bootstrap configuration
	NATSBootstrapToken   string
	NATSOutputDir        string
	NATSOperatorName     string
	NATSImportSeed       string
	NATSVerifyMode       bool
	NATSConfigPath       string
	NATSNoSystemAccount  bool
	NATSJetStream        bool
	NATSJetStreamDir     string
	NATSTLSCert          string
	NATSTLSKey           string
	NATSTLSCA            string
	NATSNoTLS            bool
	NATSOutputFormat     string
	NATSBootstrapExpires string
	NATSLocalBootstrap   bool
	NATSWriteSystemCreds bool
	NATSWritePlatform    bool
	NATSPlatformAccount  string
	NATSPlatformUser     string
	NATSSystemUser       string
	NATSAccountLimit     int
	AdminNatsAction      string
	AdminCommand         string
	// Device-code auth (RFC 8628) client
	AuthCommand   string
	AuthInstance  string
	AuthScope     string
	AuthPassword  string
	AuthNoBrowser bool
}

// logStyles defines styles for logging messages
type logStyles struct {
	info, success, warning, error lipgloss.Style
}
type model struct {
	passwordInput textinput.Model
	hash          string
	err           error
	focused       int
	copyMessage   string
	canCopy       bool
	quotes        []string
	styles        struct {
		focused, focused2, help, hint, success, error, hash, app lipgloss.Style
	}
}

// GatewayConfig represents a subset of the gateway configuration.
type GatewayConfig struct {
	Agents       map[string]AgentConfig `json:"agents"`
	CoreAddress  string                 `json:"core_address"`
	ListenAddr   string                 `json:"listen_addr"`
	PollInterval string                 `json:"poll_interval"`
	GatewayID    string                 `json:"gateway_id"`
	Partition    string                 `json:"partition"`
	ServiceName  string                 `json:"service_name"`
	ServiceType  string                 `json:"service_type"`
	Security     json.RawMessage        `json:"security,omitempty"`
}

// AgentConfig represents a subset of agent configuration.
type AgentConfig struct {
	Address  string          `json:"address"`
	Checks   []CheckConfig   `json:"checks"`
	Security json.RawMessage `json:"security,omitempty"`
}

// CheckConfig represents a service check configuration.
type CheckConfig struct {
	ServiceType string `json:"service_type"`
	ServiceName string `json:"service_name"`
	Details     string `json:"details,omitempty"`
	Port        int32  `json:"port,omitempty"`
}
