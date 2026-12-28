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

package edgeonboarding

import (
	"bytes"
	"errors"
	"fmt"
	"strings"
	"text/template"
)

var (
	// ErrOperatorJWTRequired is returned when no operator JWT is provided for config generation.
	ErrOperatorJWTRequired = errors.New("operator JWT is required")
	// ErrSystemAccountPublicKeyRequired is returned when no system account public key is provided.
	ErrSystemAccountPublicKeyRequired = errors.New("system account public key is required")
	// ErrMQTTTLSRequired is returned when MQTT is enabled without TLS and without explicit lab plaintext opt-in.
	ErrMQTTTLSRequired = errors.New("MQTT TLS is required unless MQTTAllowInsecurePlaintext is explicitly enabled")
	// ErrMQTTRequiresJetStream is returned when MQTT is enabled without JetStream.
	ErrMQTTRequiresJetStream = errors.New("MQTT listener requires JetStream to be enabled")
	// ErrPartitionRequired is returned when a partition-scoped collector permission grant is requested without a partition.
	ErrPartitionRequired = errors.New("partition is required for trapd permissions")
)

// NATSServerConfig contains parameters for generating nats-server configuration.
type NATSServerConfig struct {
	// ServerName is the name of the NATS server instance
	ServerName string

	// ListenPort is the main client connection port (default: 4222)
	ListenPort int

	// OperatorJWTPath is the path to the operator JWT file
	OperatorJWTPath string

	// SystemAccountPublicKey is the public key of the system account
	SystemAccountPublicKey string

	// ResolverDir is the directory where the JWT resolver stores account JWTs
	ResolverDir string

	// TLSEnabled enables TLS for client connections
	TLSEnabled bool

	// TLSCertPath is the path to the server certificate
	TLSCertPath string

	// TLSKeyPath is the path to the server private key
	TLSKeyPath string

	// TLSCAPath is the path to the CA certificate for client verification
	TLSCAPath string

	// TLSVerify enables mutual TLS (client certificate verification)
	TLSVerify bool

	// JetStreamEnabled enables JetStream for persistence
	JetStreamEnabled bool

	// JetStreamStoreDir is the directory for JetStream storage
	JetStreamStoreDir string

	// JetStreamMaxMemory is the maximum memory for JetStream (in bytes, 0 = default)
	JetStreamMaxMemory int64

	// JetStreamMaxFile is the maximum file storage for JetStream (in bytes, 0 = default)
	JetStreamMaxFile int64

	// ClusterEnabled enables NATS clustering
	ClusterEnabled bool

	// ClusterName is the name of the NATS cluster
	ClusterName string

	// ClusterPort is the port for cluster communication
	ClusterPort int

	// ClusterRoutes are the routes to other cluster members
	ClusterRoutes []string

	// LeafNodeEnabled enables leaf node connections
	LeafNodeEnabled bool

	// LeafNodePort is the port for leaf node connections
	LeafNodePort int

	// MQTTEnabled enables the native NATS MQTT 3.1.1 listener (opt-in; default false)
	MQTTEnabled bool

	// MQTTPort is the port for MQTT client connections (default: 8883)
	MQTTPort int

	// MQTTTLSEnabled enables TLS on the MQTT listener (default: true when MQTTEnabled)
	MQTTTLSEnabled bool

	// MQTTAllowInsecurePlaintext is an explicit lab-only escape hatch allowing plaintext MQTT
	MQTTAllowInsecurePlaintext bool

	// MQTTTLSVerify requires client mTLS certificates on the MQTT listener (opt-in high-assurance mode)
	MQTTTLSVerify bool

	// MQTTTLSCertPath overrides TLSCertPath for the MQTT listener when set
	MQTTTLSCertPath string

	// MQTTTLSKeyPath overrides TLSKeyPath for the MQTT listener when set
	MQTTTLSKeyPath string

	// MQTTTLSCAPath overrides TLSCAPath for the MQTT listener when set
	MQTTTLSCAPath string

	// HTTPMonitorPort is the port for the HTTP monitoring endpoint (0 = disabled)
	HTTPMonitorPort int

	// LogFile is the path to the log file (empty = stdout)
	LogFile string

	// Debug enables debug logging
	Debug bool

	// Trace enables trace logging
	Trace bool

	// MaxPayload is the maximum message payload size (default: 1MB)
	MaxPayload int

	// PingInterval is the interval for client pings (in seconds)
	PingInterval int

	// MaxPingsOut is the maximum outstanding pings before disconnect
	MaxPingsOut int
}

// DefaultNATSServerConfig returns a NATSServerConfig with sensible defaults.
func DefaultNATSServerConfig() *NATSServerConfig {
	return &NATSServerConfig{
		ServerName:         "serviceradar-nats",
		ListenPort:         4222,
		OperatorJWTPath:    "/etc/nats/operator.jwt",
		ResolverDir:        "/etc/nats/jwt",
		TLSEnabled:         true,
		TLSCertPath:        "/etc/nats/server.pem",
		TLSKeyPath:         "/etc/nats/server-key.pem",
		TLSCAPath:          "/etc/nats/ca.pem",
		TLSVerify:          true,
		JetStreamEnabled:   true,
		JetStreamStoreDir:  "/var/lib/nats/jetstream",
		JetStreamMaxMemory: 1 << 30,  // 1GB
		JetStreamMaxFile:   10 << 30, // 10GB
		MQTTEnabled:        false,
		MQTTPort:           8883,
		MQTTTLSEnabled:     true,
		HTTPMonitorPort:    8222,
		MaxPayload:         1 << 20, // 1MB
		PingInterval:       120,
		MaxPingsOut:        2,
	}
}

const natsConfigTemplate = `# NATS Server Configuration
# Generated by serviceradar-cli bootstrap-nats
# WARNING: This file is auto-generated. Manual edits may be overwritten.

server_name: {{ .ServerName }}
port: {{ .ListenPort }}

# Operator and system account for JWT authentication
operator: {{ .OperatorJWTPath }}
system_account: {{ .SystemAccountPublicKey }}

# JWT resolver configuration
resolver: {
  type: full
  dir: {{ .ResolverDir }}
}
{{if .TLSEnabled}}
# TLS configuration
tls {
  cert_file: {{ .TLSCertPath }}
  key_file: {{ .TLSKeyPath }}
  ca_file: {{ .TLSCAPath }}
  verify: {{ .TLSVerify }}
}
{{end}}
{{if .JetStreamEnabled}}
# JetStream configuration for persistence
jetstream {
  store_dir: {{ .JetStreamStoreDir }}
  max_memory_store: {{ .JetStreamMaxMemory }}
  max_file_store: {{ .JetStreamMaxFile }}
}
{{end}}
{{if .ClusterEnabled}}
# Cluster configuration
cluster {
  name: {{ .ClusterName }}
  port: {{ .ClusterPort }}
  routes: [
{{range .ClusterRoutes}}    nats-route://{{ . }}
{{end}}  ]
}
{{end}}
{{if .LeafNodeEnabled}}
# Leaf node configuration
leafnodes {
  port: {{ .LeafNodePort }}
}
{{end}}
{{if .MQTTEnabled}}
# Native MQTT 3.1.1 listener backed by JetStream
mqtt {
  port: {{ .MQTTPort }}
{{if .MQTTTLSEnabled}}  tls {
    cert_file: {{ .MQTTTLSCertPath }}
    key_file: {{ .MQTTTLSKeyPath }}
    ca_file: {{ .MQTTTLSCAPath }}
    verify: {{ .MQTTTLSVerify }}
  }
{{end}}}
{{end}}
{{if gt .HTTPMonitorPort 0}}
# HTTP monitoring endpoint
http_port: {{ .HTTPMonitorPort }}
{{end}}
{{if .LogFile}}
# Logging
log_file: {{ .LogFile }}
{{end}}
{{if .Debug}}
debug: true
{{end}}
{{if .Trace}}
trace: true
{{end}}

# Connection settings
max_payload: {{ .MaxPayload }}
ping_interval: "{{ .PingInterval }}s"
ping_max: {{ .MaxPingsOut }}
`

// GenerateNATSConfig generates a nats-server configuration file.
func GenerateNATSConfig(cfg *NATSServerConfig) ([]byte, error) {
	if cfg == nil {
		cfg = DefaultNATSServerConfig()
	}

	if cfg.SystemAccountPublicKey == "" {
		return nil, ErrSystemAccountPublicKeyRequired
	}

	effective := *cfg
	if effective.MQTTEnabled {
		if !effective.JetStreamEnabled {
			return nil, ErrMQTTRequiresJetStream
		}
		if !effective.MQTTTLSEnabled && !effective.MQTTAllowInsecurePlaintext {
			return nil, ErrMQTTTLSRequired
		}
		if effective.MQTTPort <= 0 {
			effective.MQTTPort = 8883
		}
		if effective.MQTTTLSEnabled {
			if effective.MQTTTLSCertPath == "" {
				effective.MQTTTLSCertPath = effective.TLSCertPath
			}
			if effective.MQTTTLSKeyPath == "" {
				effective.MQTTTLSKeyPath = effective.TLSKeyPath
			}
			if effective.MQTTTLSCAPath == "" {
				effective.MQTTTLSCAPath = effective.TLSCAPath
			}
		}
	}

	tmpl, err := template.New("nats.conf").Parse(natsConfigTemplate)
	if err != nil {
		return nil, fmt.Errorf("parse template: %w", err)
	}

	var buf bytes.Buffer
	if err := tmpl.Execute(&buf, &effective); err != nil {
		return nil, fmt.Errorf("execute template: %w", err)
	}

	return buf.Bytes(), nil
}

// NATSBootstrapFiles represents the files generated during NATS bootstrap.
type NATSBootstrapFiles struct {
	// ConfigFile is the nats.conf content
	ConfigFile []byte

	// OperatorJWT is the operator JWT content
	OperatorJWT []byte

	// SystemAccountJWT is the system account JWT content
	SystemAccountJWT []byte

	// OperatorSeed is the operator seed (sensitive - only for initial setup)
	OperatorSeed string

	// SystemAccountSeed is the system account seed (sensitive - only for initial setup)
	SystemAccountSeed string
}

// NATSBootstrapRequest contains parameters for bootstrapping a NATS server.
type NATSBootstrapRequest struct {
	// OperatorName is the name for the NATS operator
	OperatorName string

	// ExistingOperatorSeed allows importing an existing operator seed
	ExistingOperatorSeed string

	// GenerateSystemAccount indicates whether to generate a system account
	GenerateSystemAccount bool

	// ConfigOverrides allows customizing the generated configuration
	ConfigOverrides *NATSServerConfig
}

// CollectorCredsConfig contains parameters for generating collector NATS credentials.
type CollectorCredsConfig struct {
	// Namespace is the namespace for subject prefixing
	Namespace string

	// CollectorType is the type of collector (flowgger, trapd, netflow, otel)
	CollectorType string

	// UserName is the NATS user name
	UserName string

	// CredsContent is the .creds file content
	CredsContent string

	// ConfigContent is the collector-specific configuration
	ConfigContent string
}

// EncodeTrapPartitionToken encodes a partition name into a single NATS-safe
// subject token matching rust/snmp-trap, Elixir ManagedComponentNatsPermissions,
// and Helm serviceradar.trapPartitionToken.
func EncodeTrapPartitionToken(partition string) string {
	const hex = "0123456789abcdef"
	var out strings.Builder
	out.Grow(len(partition))
	for i := range len(partition) {
		b := partition[i]
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' {
			out.WriteByte(b)
		} else {
			out.WriteByte('_')
			out.WriteByte(hex[b>>4])
			out.WriteByte(hex[b&0x0f])
		}
	}
	return out.String()
}

// GenerateCollectorPermissions returns NATS permissions for a specific collector type.
// For trapd, partition is required and is encoded so the credential can publish
// only to its assigned partition's blocks.
func GenerateCollectorPermissions(namespace, collectorType, partition string) (publishAllow, subscribeAllow []string, err error) {
	prefix := namespace + "."

	switch collectorType {
	case "flowgger":
		publishAllow = []string{
			prefix + "logs.normalized.syslog",
		}
		subscribeAllow = []string{"_INBOX.>"}

	case "trapd":
		if strings.TrimSpace(partition) == "" {
			return nil, nil, ErrPartitionRequired
		}
		token := EncodeTrapPartitionToken(partition)
		publishAllow = []string{
			prefix + "traps.snmp.v1." + token + ".*",
			prefix + "metrics.trapd.*",
		}
		subscribeAllow = []string{"_INBOX.>"}

	case "netflow":
		publishAllow = []string{
			prefix + "netflow.>",
			prefix + "events.netflow.>",
		}
		subscribeAllow = []string{}

	case "otel":
		publishAllow = []string{
			prefix + "otel.traces.>",
			prefix + "otel.metrics.>",
			prefix + "logs.otel",
		}
		subscribeAllow = []string{}

	default:
		// Generic collector permissions
		publishAllow = []string{
			prefix + "events.>",
		}
		subscribeAllow = []string{}
	}

	return publishAllow, subscribeAllow, nil
}
