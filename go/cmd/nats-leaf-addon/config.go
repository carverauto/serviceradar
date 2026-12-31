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
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/url"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const (
	defaultLocalListen        = "127.0.0.1:4222"
	defaultMonitorListen      = "127.0.0.1:8222"
	defaultStoreDir           = "/var/lib/serviceradar/addons/nats-leaf/jetstream"
	defaultLameDuckDuration   = "30s"
	defaultLameDuckGrace      = "5s"
	defaultMQTTPort           = 8883
	maxRedactedErrorLen       = 512
	defaultShutdownGraceExtra = 5 * time.Second
)

var (
	serverNamePattern = regexp.MustCompile(`^[A-Za-z0-9_.-]+$`)
	domainPattern     = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	byteSizePattern   = regexp.MustCompile(`^([1-9][0-9]*)([KMGTPkmgtp]i?[Bb]?|[Bb])?$`)
	pemBlockPattern   = regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)

	errInvalidSize          = errors.New("invalid size")
	errInvalidConfig        = errors.New("invalid config")
	errInvalidAddress       = errors.New("invalid address")
	errInvalidUpstreamURL   = errors.New("invalid upstream_url")
	errInvalidDuration      = errors.New("invalid duration")
	errInvalidCreds         = errors.New("invalid credentials")
	errInvalidTLS           = errors.New("invalid tls config")
	errInvalidIdentity      = errors.New("invalid direct_leaf_identities entry")
	errInvalidLocalAuthFile = errors.New("invalid local_auth_file")
	errInvalidMQTT          = errors.New("invalid mqtt config")
)

// ByteSize represents a finite positive JetStream storage bound parsed from
// either a positive JSON integer or a NATS size string (e.g. "1G", "512MiB").
type ByteSize struct {
	Raw   string
	Bytes int64
}

func (b *ByteSize) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return fmt.Errorf("%w: must be a finite positive integer or size string", errInvalidSize)
	}
	if trimmed[0] == '"' {
		var s string
		if err := json.Unmarshal(trimmed, &s); err != nil {
			return fmt.Errorf("%w: %w", errInvalidSize, err)
		}
		parsed, err := parseByteSizeString(s)
		if err != nil {
			return err
		}
		*b = parsed
		return nil
	}
	if bytes.ContainsAny(trimmed, ".eE") {
		return fmt.Errorf("%w: must be an integer byte count, not a floating-point number", errInvalidSize)
	}
	var n int64
	if err := json.Unmarshal(trimmed, &n); err != nil {
		return fmt.Errorf("%w: %w", errInvalidSize, err)
	}
	if n <= 0 {
		return fmt.Errorf("%w: must be greater than zero", errInvalidSize)
	}
	*b = ByteSize{
		Raw:   strconv.FormatInt(n, 10),
		Bytes: n,
	}
	return nil
}

func (b ByteSize) MarshalJSON() ([]byte, error) {
	return json.Marshal(b.Raw)
}

func parseByteSizeString(s string) (ByteSize, error) {
	if s == "" || s != strings.TrimSpace(s) {
		return ByteSize{}, fmt.Errorf("%w %q: must be a finite positive size", errInvalidSize, s)
	}
	if strings.EqualFold(s, "unlimited") {
		return ByteSize{}, fmt.Errorf("%w: size cannot be unlimited", errInvalidSize)
	}
	m := byteSizePattern.FindStringSubmatch(s)
	if m == nil {
		return ByteSize{}, fmt.Errorf("%w %q: must be a finite positive integer or NATS size string", errInvalidSize, s)
	}
	val, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil || val <= 0 {
		return ByteSize{}, fmt.Errorf("%w %q: must be a positive finite integer", errInvalidSize, s)
	}
	mult, err := sizeMultiplier(m[2])
	if err != nil {
		return ByteSize{}, fmt.Errorf("%w %q: %w", errInvalidSize, s, err)
	}
	if val > math.MaxInt64/mult {
		return ByteSize{}, fmt.Errorf("%w %q: overflows int64", errInvalidSize, s)
	}
	return ByteSize{
		Raw:   s,
		Bytes: val * mult,
	}, nil
}

func sizeMultiplier(unit string) (int64, error) {
	switch strings.ToUpper(unit) {
	case "", "B":
		return 1, nil
	case "K", "KB":
		return 1000, nil
	case "KI", "KIB":
		return 1024, nil
	case "M", "MB":
		return 1000 * 1000, nil
	case "MI", "MIB":
		return 1024 * 1024, nil
	case "G", "GB":
		return 1000 * 1000 * 1000, nil
	case "GI", "GIB":
		return 1024 * 1024 * 1024, nil
	case "T", "TB":
		return 1000 * 1000 * 1000 * 1000, nil
	case "TI", "TIB":
		return 1024 * 1024 * 1024 * 1024, nil
	case "P", "PB":
		return 1000 * 1000 * 1000 * 1000 * 1000, nil
	case "PI", "PIB":
		return 1024 * 1024 * 1024 * 1024 * 1024, nil
	default:
		return 0, fmt.Errorf("%w: unsupported size unit %q", errInvalidSize, unit)
	}
}

type TLSConfig struct {
	CAFile   string `json:"ca_file,omitempty"`
	CertFile string `json:"cert_file,omitempty"`
	KeyFile  string `json:"key_file,omitempty"`
	CAPEM    string `json:"ca_pem,omitempty"`
	CertPEM  string `json:"cert_pem,omitempty"`
	KeyPEM   string `json:"key_pem,omitempty"`
}

type DirectLeafScope struct {
	Publish   []string `json:"publish"`
	Subscribe []string `json:"subscribe"`
}

type DirectLeafIdentity struct {
	ComponentID string          `json:"component_id"`
	PartitionID string          `json:"partition_id"`
	Scope       DirectLeafScope `json:"scope"`
}

type MQTTConfig struct {
	Enabled                bool   `json:"enabled"`
	Port                   int    `json:"port"`
	TLS                    *bool  `json:"tls,omitempty"`
	AllowInsecurePlaintext bool   `json:"allow_insecure_plaintext"`
	CAFile                 string `json:"ca_file,omitempty"`
	CertFile               string `json:"cert_file,omitempty"`
	KeyFile                string `json:"key_file,omitempty"`
}

func (m *MQTTConfig) tlsEnabled() bool {
	if m == nil || m.TLS == nil {
		return true
	}
	return *m.TLS
}

type Config struct {
	ServerName              string               `json:"server_name"`
	JetStreamDomain         string               `json:"jetstream_domain"`
	LocalListen             string               `json:"local_listen"`
	MonitorListen           string               `json:"monitor_listen"`
	AllowNonLoopbackMonitor bool                 `json:"allow_non_loopback_monitor"`
	StoreDir                string               `json:"store_dir"`
	UpstreamURL             string               `json:"upstream_url"`
	Account                 string               `json:"account,omitempty"`
	JetStreamMaxMemory      *ByteSize            `json:"jetstream_max_memory"`
	JetStreamMaxFile        *ByteSize            `json:"jetstream_max_file"`
	DenyExports             []string             `json:"deny_exports"`
	LameDuckDuration        string               `json:"lame_duck_duration"`
	LameDuckGracePeriod     string               `json:"lame_duck_grace_period"`
	Debug                   bool                 `json:"debug"`
	VerifyAndMap            *bool                `json:"verify_and_map,omitempty"`
	RequireHybridKex        *bool                `json:"require_hybrid_kex,omitempty"`
	CredsContent            string               `json:"creds_content,omitempty"`
	CredsFile               string               `json:"creds_file,omitempty"`
	LocalTLS                *TLSConfig           `json:"local_tls,omitempty"`
	UpstreamTLS             *TLSConfig           `json:"upstream_tls,omitempty"`
	LocalAuthFile           string               `json:"local_auth_file,omitempty"`
	DirectLeafIdentities    []DirectLeafIdentity `json:"direct_leaf_identities"`
	MQTT                    *MQTTConfig          `json:"mqtt,omitempty"`

	lameDuckDur   time.Duration
	lameDuckGrace time.Duration
}

func (c *Config) verifyAndMapEnabled() bool {
	if c.VerifyAndMap == nil {
		return true
	}
	return *c.VerifyAndMap
}

func (c *Config) hybridKexEnabled() bool {
	if c.RequireHybridKex == nil {
		return true
	}
	return *c.RequireHybridKex
}

func parseAndValidateConfig(raw []byte) (*Config, error) {
	if len(bytes.TrimSpace(raw)) == 0 {
		return nil, fmt.Errorf("%w: configuration JSON is empty", errInvalidConfig)
	}

	var cfg Config
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("invalid configuration JSON: %w", err)
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("%w: configuration JSON must contain a single object", errInvalidConfig)
	}

	applyDefaults(&cfg)

	if err := validateConfig(&cfg); err != nil {
		return nil, err
	}
	return &cfg, nil
}

func applyDefaults(cfg *Config) {
	if cfg.LocalListen == "" {
		cfg.LocalListen = defaultLocalListen
	}
	if cfg.MonitorListen == "" {
		cfg.MonitorListen = defaultMonitorListen
	}
	if cfg.StoreDir == "" {
		cfg.StoreDir = defaultStoreDir
	}
	if cfg.LameDuckDuration == "" {
		cfg.LameDuckDuration = defaultLameDuckDuration
	}
	if cfg.LameDuckGracePeriod == "" {
		cfg.LameDuckGracePeriod = defaultLameDuckGrace
	}
	if cfg.VerifyAndMap == nil {
		v := true
		cfg.VerifyAndMap = &v
	}
	if cfg.RequireHybridKex == nil {
		v := true
		cfg.RequireHybridKex = &v
	}
	if cfg.DenyExports == nil {
		cfg.DenyExports = []string{}
	}
	if cfg.DirectLeafIdentities == nil {
		cfg.DirectLeafIdentities = []DirectLeafIdentity{}
	}
	if cfg.MQTT != nil {
		if cfg.MQTT.Port == 0 {
			cfg.MQTT.Port = defaultMQTTPort
		}
		if cfg.MQTT.TLS == nil {
			v := true
			cfg.MQTT.TLS = &v
		}
	}
}

func validateConfig(cfg *Config) error {
	if err := validateCoreFields(cfg); err != nil {
		return err
	}
	if err := validateDurations(cfg); err != nil {
		return err
	}
	if err := validateCredentials(cfg); err != nil {
		return err
	}
	if err := validateTLSConfig("local_tls", cfg.LocalTLS); err != nil {
		return err
	}
	if err := validateTLSConfig("upstream_tls", cfg.UpstreamTLS); err != nil {
		return err
	}
	if err := validateDirectLeafIdentities(cfg.DirectLeafIdentities); err != nil {
		return err
	}
	if err := validateLocalAuthFile(cfg); err != nil {
		return err
	}
	return validateMQTTConfig(cfg.MQTT)
}

func validateCoreFields(cfg *Config) error {
	if cfg.ServerName == "" || len(cfg.ServerName) > 128 || !serverNamePattern.MatchString(cfg.ServerName) {
		return fmt.Errorf("%w: server_name must match ^[A-Za-z0-9_.-]+$ (max 128 chars)", errInvalidConfig)
	}
	if cfg.JetStreamDomain == "" || len(cfg.JetStreamDomain) > 128 || !domainPattern.MatchString(cfg.JetStreamDomain) {
		return fmt.Errorf("%w: jetstream_domain must match ^[A-Za-z0-9_-]+$ (max 128 chars)", errInvalidConfig)
	}
	if cfg.JetStreamMaxMemory == nil || cfg.JetStreamMaxMemory.Bytes <= 0 {
		return fmt.Errorf("%w: jetstream_max_memory must be a finite positive size", errInvalidConfig)
	}
	if cfg.JetStreamMaxFile == nil || cfg.JetStreamMaxFile.Bytes <= 0 {
		return fmt.Errorf("%w: jetstream_max_file must be a finite positive size", errInvalidConfig)
	}
	if err := validateHostPort(cfg.LocalListen, "local_listen"); err != nil {
		return err
	}
	if err := validateHostPort(cfg.MonitorListen, "monitor_listen"); err != nil {
		return err
	}
	if !cfg.AllowNonLoopbackMonitor && !isLoopbackAddr(cfg.MonitorListen) {
		return fmt.Errorf("%w: monitor_listen %q must bind a loopback address unless allow_non_loopback_monitor is true", errInvalidAddress, cfg.MonitorListen)
	}
	if !filepath.IsAbs(cfg.StoreDir) || hasControlChars(cfg.StoreDir) {
		return fmt.Errorf("%w: store_dir must be an absolute path without control characters", errInvalidConfig)
	}
	cfg.StoreDir = filepath.Clean(cfg.StoreDir)

	if err := validateUpstreamURL(cfg.UpstreamURL); err != nil {
		return err
	}
	if cfg.Account != "" && hasControlChars(cfg.Account) {
		return fmt.Errorf("%w: account must not contain control characters", errInvalidConfig)
	}
	for _, subj := range cfg.DenyExports {
		if strings.TrimSpace(subj) == "" || hasControlChars(subj) {
			return fmt.Errorf("%w: deny_exports entries must be non-empty strings without control characters", errInvalidConfig)
		}
	}
	return nil
}

func validateDurations(cfg *Config) error {
	ldm, err := time.ParseDuration(cfg.LameDuckDuration)
	if err != nil || ldm < 30*time.Second {
		return fmt.Errorf("%w: lame_duck_duration %q must be at least 30s (nats-server minimum)", errInvalidDuration, cfg.LameDuckDuration)
	}
	grace, err := time.ParseDuration(cfg.LameDuckGracePeriod)
	if err != nil || grace < 0 {
		return fmt.Errorf("%w: lame_duck_grace_period %q must be a non-negative duration", errInvalidDuration, cfg.LameDuckGracePeriod)
	}
	if grace >= ldm {
		return fmt.Errorf("%w: lame_duck_grace_period %q must be less than lame_duck_duration %q", errInvalidDuration, cfg.LameDuckGracePeriod, cfg.LameDuckDuration)
	}
	cfg.lameDuckDur = ldm
	cfg.lameDuckGrace = grace
	return nil
}

func validateCredentials(cfg *Config) error {
	if cfg.CredsContent != "" && cfg.CredsFile != "" {
		return fmt.Errorf("%w: creds_content and creds_file cannot both be set", errInvalidCreds)
	}
	if cfg.CredsContent != "" && strings.TrimSpace(cfg.CredsContent) == "" {
		return fmt.Errorf("%w: creds_content must not be whitespace-only", errInvalidCreds)
	}
	if cfg.CredsFile != "" && (strings.TrimSpace(cfg.CredsFile) == "" || hasControlChars(cfg.CredsFile)) {
		return fmt.Errorf("%w: creds_file must be a non-empty path without control characters", errInvalidCreds)
	}
	return nil
}

func validateLocalAuthFile(cfg *Config) error {
	if cfg.LocalAuthFile == "" {
		return nil
	}
	if strings.TrimSpace(cfg.LocalAuthFile) != cfg.LocalAuthFile ||
		hasControlChars(cfg.LocalAuthFile) ||
		strings.ContainsAny(cfg.LocalAuthFile, `"'`) {
		return fmt.Errorf("%w: must be an absolute path without control characters, quotes, or surrounding whitespace", errInvalidLocalAuthFile)
	}
	if !filepath.IsAbs(cfg.LocalAuthFile) {
		return fmt.Errorf("%w: must be an absolute path", errInvalidLocalAuthFile)
	}
	for _, seg := range strings.Split(cfg.LocalAuthFile, "/") {
		if seg == ".." {
			return fmt.Errorf("%w: must not contain '..' path segments", errInvalidLocalAuthFile)
		}
	}
	cfg.LocalAuthFile = filepath.Clean(cfg.LocalAuthFile)
	if len(cfg.DirectLeafIdentities) > 0 {
		return fmt.Errorf("%w: local_auth_file and direct_leaf_identities cannot both be set", errInvalidLocalAuthFile)
	}
	return nil
}

func validateDirectLeafIdentities(identities []DirectLeafIdentity) error {
	for i, id := range identities {
		if strings.TrimSpace(id.ComponentID) == "" || hasControlChars(id.ComponentID) {
			return fmt.Errorf("%w: direct_leaf_identities[%d].component_id is invalid", errInvalidIdentity, i)
		}
		if strings.TrimSpace(id.PartitionID) == "" || hasControlChars(id.PartitionID) {
			return fmt.Errorf("%w: direct_leaf_identities[%d].partition_id is invalid", errInvalidIdentity, i)
		}
		if id.Scope.Publish == nil || id.Scope.Subscribe == nil {
			return fmt.Errorf("%w: direct_leaf_identities[%d].scope must include publish and subscribe arrays", errInvalidIdentity, i)
		}
		if err := validateSubjectList(id.Scope.Publish, i, "publish"); err != nil {
			return err
		}
		if err := validateSubjectList(id.Scope.Subscribe, i, "subscribe"); err != nil {
			return err
		}
	}
	return nil
}

func validateSubjectList(subjects []string, idx int, direction string) error {
	for _, s := range subjects {
		if strings.TrimSpace(s) == "" || hasControlChars(s) {
			return fmt.Errorf("%w: direct_leaf_identities[%d].scope.%s contains an invalid subject", errInvalidIdentity, idx, direction)
		}
	}
	return nil
}

func validateMQTTConfig(mqtt *MQTTConfig) error {
	if mqtt == nil || !mqtt.Enabled {
		return nil
	}
	if mqtt.Port < 1 || mqtt.Port > 65535 {
		return fmt.Errorf("%w: mqtt.port must be between 1 and 65535, got %d", errInvalidMQTT, mqtt.Port)
	}
	if !mqtt.tlsEnabled() && !mqtt.AllowInsecurePlaintext {
		return fmt.Errorf("%w: mqtt.tls=false requires explicit allow_insecure_plaintext=true", errInvalidMQTT)
	}
	if (mqtt.CertFile == "") != (mqtt.KeyFile == "") {
		return fmt.Errorf("%w: mqtt cert_file and key_file must both be specified or both omitted", errInvalidMQTT)
	}
	for _, p := range []string{mqtt.CAFile, mqtt.CertFile, mqtt.KeyFile} {
		if p != "" && hasControlChars(p) {
			return fmt.Errorf("%w: mqtt TLS file paths must not contain control characters", errInvalidMQTT)
		}
	}
	return nil
}

func validateTLSConfig(field string, t *TLSConfig) error {
	if t == nil {
		return nil
	}
	if t.CAFile != "" && t.CAPEM != "" {
		return fmt.Errorf("%w: %s cannot specify both ca_file and ca_pem", errInvalidTLS, field)
	}
	if t.CertFile != "" && t.CertPEM != "" {
		return fmt.Errorf("%w: %s cannot specify both cert_file and cert_pem", errInvalidTLS, field)
	}
	if t.KeyFile != "" && t.KeyPEM != "" {
		return fmt.Errorf("%w: %s cannot specify both key_file and key_pem", errInvalidTLS, field)
	}
	if t.CertFile != "" && t.KeyPEM != "" {
		return fmt.Errorf("%w: %s cannot mix cert_file with key_pem", errInvalidTLS, field)
	}
	if t.KeyFile != "" && t.CertPEM != "" {
		return fmt.Errorf("%w: %s cannot mix key_file with cert_pem", errInvalidTLS, field)
	}
	if (t.CertFile == "") != (t.KeyFile == "") {
		return fmt.Errorf("%w: %s must specify both cert_file and key_file together", errInvalidTLS, field)
	}
	if (t.CertPEM == "") != (t.KeyPEM == "") {
		return fmt.Errorf("%w: %s must specify both cert_pem and key_pem together", errInvalidTLS, field)
	}
	for _, p := range []string{t.CAFile, t.CertFile, t.KeyFile} {
		if p != "" && (strings.TrimSpace(p) == "" || hasControlChars(p)) {
			return fmt.Errorf("%w: %s contains an invalid file path", errInvalidTLS, field)
		}
	}
	for _, pem := range []string{t.CAPEM, t.CertPEM, t.KeyPEM} {
		if pem != "" && strings.TrimSpace(pem) == "" {
			return fmt.Errorf("%w: %s inline PEM must not be whitespace-only", errInvalidTLS, field)
		}
	}
	return nil
}

func validateHostPort(addr, field string) error {
	if hasControlChars(addr) {
		return fmt.Errorf("%w: %s must not contain control characters", errInvalidAddress, field)
	}
	host, portStr, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("%w: %s %q must be a valid host:port", errInvalidAddress, field, addr)
	}
	if host == "" {
		return fmt.Errorf("%w: %s %q must include a host", errInvalidAddress, field, addr)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 1 || port > 65535 {
		return fmt.Errorf("%w: %s port %q must be between 1 and 65535", errInvalidAddress, field, portStr)
	}
	return nil
}

func isLoopbackAddr(addr string) bool {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return false
	}
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func validateUpstreamURL(raw string) error {
	if raw == "" || hasControlChars(raw) {
		return fmt.Errorf("%w: upstream_url is required", errInvalidUpstreamURL)
	}
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("%w: %w", errInvalidUpstreamURL, err)
	}
	if u.Scheme != "nats" && u.Scheme != "tls" {
		return fmt.Errorf("%w: scheme must be nats or tls, got %q", errInvalidUpstreamURL, u.Scheme)
	}
	if u.User != nil {
		return fmt.Errorf("%w: must not contain embedded userinfo", errInvalidUpstreamURL)
	}
	if u.Hostname() == "" {
		return fmt.Errorf("%w: must include a host", errInvalidUpstreamURL)
	}
	return nil
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func (c *Config) canonicalDigest() (string, error) {
	data, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:]), nil
}

func (c *Config) secrets() []string {
	var out []string
	if c == nil {
		return out
	}
	if c.CredsContent != "" {
		out = append(out, c.CredsContent, strings.TrimSpace(c.CredsContent))
		for _, line := range strings.Split(c.CredsContent, "\n") {
			line = strings.TrimSpace(line)
			if len(line) >= 16 && !strings.HasPrefix(line, "-") {
				out = append(out, line)
			}
		}
	}
	if c.LocalTLS != nil && c.LocalTLS.KeyPEM != "" {
		out = append(out, c.LocalTLS.KeyPEM, strings.TrimSpace(c.LocalTLS.KeyPEM))
	}
	if c.UpstreamTLS != nil && c.UpstreamTLS.KeyPEM != "" {
		out = append(out, c.UpstreamTLS.KeyPEM, strings.TrimSpace(c.UpstreamTLS.KeyPEM))
	}
	return out
}

func (c *Config) shutdownWaitDuration() time.Duration {
	if c == nil {
		return 30*time.Second + 5*time.Second + defaultShutdownGraceExtra
	}
	return c.lameDuckDur + c.lameDuckGrace + defaultShutdownGraceExtra
}

// needsRestart reports whether transitioning from prev to next requires a
// controlled lame-duck restart instead of a live SIGHUP reload.
func needsRestart(prev, next *Config) bool {
	if prev == nil || next == nil {
		return true
	}
	if prev.ServerName != next.ServerName ||
		prev.LocalListen != next.LocalListen ||
		prev.MonitorListen != next.MonitorListen ||
		prev.AllowNonLoopbackMonitor != next.AllowNonLoopbackMonitor ||
		prev.StoreDir != next.StoreDir ||
		prev.JetStreamDomain != next.JetStreamDomain ||
		prev.JetStreamMaxMemory.Bytes != next.JetStreamMaxMemory.Bytes ||
		prev.JetStreamMaxFile.Bytes != next.JetStreamMaxFile.Bytes ||
		prev.LocalAuthFile != next.LocalAuthFile {
		return true
	}
	if (prev.LocalTLS == nil) != (next.LocalTLS == nil) {
		return true
	}
	if (prev.UpstreamTLS == nil) != (next.UpstreamTLS == nil) {
		return true
	}
	prevMQTTEnabled := prev.MQTT != nil && prev.MQTT.Enabled
	nextMQTTEnabled := next.MQTT != nil && next.MQTT.Enabled
	if prevMQTTEnabled != nextMQTTEnabled {
		return true
	}
	if prevMQTTEnabled && nextMQTTEnabled {
		if prev.MQTT.Port != next.MQTT.Port || prev.MQTT.tlsEnabled() != next.MQTT.tlsEnabled() {
			return true
		}
	}
	return false
}

func redactSecrets(msg string, secrets ...string) string {
	out := msg
	for _, secret := range secrets {
		if secret != "" {
			out = strings.ReplaceAll(out, secret, "[REDACTED]")
		}
	}
	out = pemBlockPattern.ReplaceAllString(out, "[REDACTED]")
	if len(out) > maxRedactedErrorLen {
		out = out[:maxRedactedErrorLen]
	}
	return out
}
