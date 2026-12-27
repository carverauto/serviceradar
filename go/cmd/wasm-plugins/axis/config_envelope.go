package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	defaultAxisHTTPPort  = 80
	defaultAxisHTTPSPort = 443
	defaultAxisRTSPPort  = 554
)

// pluginInputsEnvelope is the typed view of a serviceradar.plugin_inputs.v1
// payload. The template applies to the entire assignment, so each camera's
// host comes from its resolved SRQL item when device targets are available.
type pluginInputsEnvelope struct {
	Schema   string             `json:"schema"`
	Template json.RawMessage    `json:"template"`
	Inputs   []pluginInputGroup `json:"inputs"`
}

type pluginInputGroup struct {
	Entity string            `json:"entity"`
	Items  []pluginInputItem `json:"items"`
}

// pluginInputItem is a single resolved SRQL target. The camera host is derived
// from ip -> device_ip -> host -> hostname -> name (ip preferred).
type pluginInputItem struct {
	IP               string `json:"ip"`
	DeviceIP         string `json:"device_ip"`
	Host             string `json:"host"`
	Hostname         string `json:"hostname"`
	Name             string `json:"name"`
	UID              string `json:"uid"`
	DeviceUID        string `json:"device_uid"`
	DeviceID         string `json:"device_id"`
	MAC              string `json:"mac"`
	Serial           string `json:"serial"`
	CredentialRuleID string `json:"credential_rule_id"`
}

// axisTarget is one resolved camera target carried by an assignment.
type axisTarget struct {
	Host             string
	Hostname         string
	UID              string
	MAC              string
	Serial           string
	CredentialRuleID string
}

func (item pluginInputItem) host() string {
	return firstNonBlank(
		item.IP,
		item.DeviceIP,
		item.Host,
		item.Hostname,
		item.Name,
	)
}

func (item pluginInputItem) toTarget() axisTarget {
	return axisTarget{
		Host:             item.host(),
		Hostname:         firstNonBlank(item.Hostname, item.Name),
		UID:              firstNonBlank(item.UID, item.DeviceUID, item.DeviceID),
		MAC:              strings.TrimSpace(item.MAC),
		Serial:           strings.TrimSpace(item.Serial),
		CredentialRuleID: strings.TrimSpace(item.CredentialRuleID),
	}
}

// axisTargetBatch is the ordered, deduplicated set of camera targets an
// assignment carries. Targets are indexed by hardware identity (serial, and MAC
// and serial normalized without separators; AXIS serial numbers are the
// camera's MAC without separators) and, separately, by address: the effective
// HTTP endpoint (host plus any configured http_port), its IP endpoint form,
// hostname and device UID (case-insensitive). Hardware identity always wins
// over an address, and an address several targets share names none of them.
type axisTargetBatch struct {
	Targets []axisTarget
	byID    map[string]int
	// fleet is set for a plugin-inputs envelope, whatever its size; only a
	// standalone single-host configuration carries no target list.
	fleet bool
}

const ambiguousAxisAddress = -1

func newAxisTargetBatch(targets []axisTarget, baseCfg Config) axisTargetBatch {
	batch := axisTargetBatch{Targets: targets, byID: make(map[string]int, len(targets)*7)}
	for i, t := range targets {
		batch.index("serial:"+strings.ToLower(strings.TrimSpace(t.Serial)), t.Serial, i)
		for _, candidate := range []string{t.MAC, t.Serial} {
			batch.index("hex:"+normalizeHexIdentifier(candidate), candidate, i)
		}
		base := axisTargetEndpoint(baseCfg, t)
		addresses := map[string]struct{}{}
		for _, candidate := range []string{base, axisEndpointID(base), t.Hostname, t.UID} {
			if key := strings.ToLower(strings.TrimSpace(candidate)); key != "" {
				addresses[key] = struct{}{}
			}
		}
		for key := range addresses {
			if j, exists := batch.byID["addr:"+key]; exists && j != i {
				batch.byID["addr:"+key] = ambiguousAxisAddress
				continue
			}
			batch.byID["addr:"+key] = i
		}
	}
	return batch
}

// axisTargetEndpoint is the HTTP endpoint the plugin contacts a target at, once
// its credential rule binding is applied; it also distinguishes targets.
func axisTargetEndpoint(baseCfg Config, t axisTarget) string {
	if targetCfg, err := resolveTargetConfig(baseCfg, t); err == nil {
		return axisHTTPBaseHost(targetCfg)
	}
	return strings.TrimSpace(t.Host)
}

func (b axisTargetBatch) index(key, candidate string, i int) {
	if strings.TrimSpace(candidate) == "" {
		return
	}
	if _, exists := b.byID[key]; !exists {
		b.byID[key] = i
	}
}

// lookupHardware returns the target whose serial, or normalized MAC or serial,
// is vendorCameraID. An IP endpoint is never a hardware identity.
func (b axisTargetBatch) lookupHardware(vendorCameraID string) (axisTarget, bool) {
	needle := strings.TrimSpace(vendorCameraID)
	if needle == "" || axisEndpointID(needle) != "" {
		return axisTarget{}, false
	}
	if i, ok := b.byID["serial:"+strings.ToLower(needle)]; ok {
		return b.Targets[i], true
	}
	if norm := normalizeHexIdentifier(needle); norm != "" {
		if i, ok := b.byID["hex:"+norm]; ok {
			return b.Targets[i], true
		}
	}
	return axisTarget{}, false
}

// lookupAddress returns the target at address and how many targets it names:
// zero, one, or ambiguousAxisAddress when several targets share it.
func (b axisTargetBatch) lookupAddress(address string) (axisTarget, int) {
	needle := strings.ToLower(strings.TrimSpace(address))
	if needle == "" {
		return axisTarget{}, 0
	}
	i, ok := b.byID["addr:"+needle]
	switch {
	case !ok:
		return axisTarget{}, 0
	case i == ambiguousAxisAddress:
		return axisTarget{}, ambiguousAxisAddress
	default:
		return b.Targets[i], 1
	}
}

// lookup returns the target identified by vendorCameraID: by hardware
// identity, and only then by an address exactly one target has.
func (b axisTargetBatch) lookup(vendorCameraID string) (axisTarget, bool) {
	if target, ok := b.lookupHardware(vendorCameraID); ok {
		return target, true
	}
	target, matches := b.lookupAddress(vendorCameraID)
	return target, matches == 1
}

// hardwareNeedle is vendorCameraID normalized for comparison with a camera's
// reported serial or MAC; an IP endpoint has none.
func hardwareNeedle(vendorCameraID string) string {
	if axisEndpointID(vendorCameraID) != "" {
		return ""
	}
	return normalizeHexIdentifier(vendorCameraID)
}

// lookupHost returns the target whose address is host.
func (b axisTargetBatch) lookupHost(host string) (axisTarget, bool) {
	needle := strings.TrimSpace(host)
	if needle == "" {
		return axisTarget{}, false
	}
	for _, t := range b.Targets {
		if strings.EqualFold(strings.TrimSpace(t.Host), needle) {
			return t, true
		}
	}
	return axisTarget{}, false
}

func normalizeHexIdentifier(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(len(trimmed))
	for i := 0; i < len(trimmed); i++ {
		ch := trimmed[i]
		if ch == ':' || ch == '-' || ch == '.' || ch == ' ' {
			continue
		}
		if ch >= 'a' && ch <= 'z' {
			ch -= 'a' - 'A'
		}
		b.WriteByte(ch)
	}
	return b.String()
}

// defaultConfig returns the AXIS inventory plugin defaults. Timeout is left
// empty so timeout_ms (or the legacy timeout string) drives the effective value
// via normalizeTimeout; scheme defaults to https to match the credential
// materializer from this package's credential profile params_template.
func defaultConfig() Config {
	base := sdk.DefaultCameraPluginConfig()
	base.Scheme = "https"
	base.Timeout = ""
	return Config{
		CameraPluginConfig: base,
		RTSPPort:           defaultAxisRTSPPort,
	}
}

// loadRawConfigBytes returns the raw host-provided config bytes by decoding into
// a json.RawMessage. This lets the plugin detect and parse the plugin_inputs
// envelope itself (host is injected per target, not inline).
func loadRawConfigBytes() (json.RawMessage, error) {
	var raw json.RawMessage
	if err := sdk.LoadConfig(&raw); err != nil {
		return nil, err
	}
	return raw, nil
}

// decodeConfig parses the host-provided config, transparently handling both a
// flat config object and a serviceradar.plugin_inputs.v1 envelope. Host is the
// first resolvable target, with its rule_bindings overlay applied when present.
func decodeConfig(raw []byte) (Config, error) {
	cfg, batch, err := decodeTargets(raw)
	if err != nil {
		return cfg, err
	}
	if len(batch.Targets) > 0 {
		return resolveTargetConfig(cfg, batch.Targets[0])
	}
	return cfg, nil
}

// resolveTargetConfig returns the effective Config for one camera target by
// copying baseCfg, overlaying template.rule_bindings[target.CredentialRuleID]
// when rule_bindings is present on the envelope, and then applying the target
// address. Missing or malformed rule bindings fail only the affected target with
// a non-secret error.
func resolveTargetConfig(baseCfg Config, target axisTarget) (Config, error) {
	resolved := baseCfg
	resolved.RuleBindings = nil

	ruleID := strings.TrimSpace(target.CredentialRuleID)
	if ruleID != "" && baseCfg.RuleBindings != nil {
		bindingRaw, ok := baseCfg.RuleBindings[ruleID]
		if !ok {
			return Config{}, fmt.Errorf("missing rule binding for credential_rule_id %q", ruleID)
		}
		trimmed := bytes.TrimSpace(bindingRaw)
		if len(trimmed) == 0 || trimmed[0] != '{' {
			return Config{}, fmt.Errorf("invalid rule binding for credential_rule_id %q", ruleID)
		}
		prevTimeout := resolved.Timeout
		prevTimeoutMS := resolved.TimeoutMS
		if err := json.Unmarshal(trimmed, &resolved); err != nil {
			// Never include raw unmarshal details that could echo secret values.
			return Config{}, fmt.Errorf("invalid rule binding for credential_rule_id %q", ruleID)
		}
		resolved.RuleBindings = nil
		if resolved.TimeoutMS != prevTimeoutMS {
			normalizeTimeout(&resolved)
		} else if resolved.Timeout != prevTimeout {
			resolved.TimeoutMS = 0
		} else {
			normalizeTimeout(&resolved)
		}
		if strings.TrimSpace(resolved.CredentialRuleID) == "" {
			resolved.CredentialRuleID = ruleID
		}
	}

	if host := strings.TrimSpace(target.Host); host != "" {
		resolved.Host = host
	}
	return resolved, nil
}

// effectiveFleetBatchSettings resolves fleet-level pagination and HTTP batch
// concurrency limits from baseCfg, falling back to the smallest positive value
// declared across rule_bindings when top-level template omits them.
func effectiveFleetBatchSettings(baseCfg Config) (int, int) {
	batchSize := baseCfg.BatchSize
	concurrency := baseCfg.HTTPBatchConcurrency
	if (batchSize <= 0 || concurrency <= 0) && len(baseCfg.RuleBindings) > 0 {
		minBatch := 0
		minConcur := 0
		for _, raw := range baseCfg.RuleBindings {
			var probe struct {
				BatchSize            int `json:"batch_size"`
				HTTPBatchConcurrency int `json:"http_batch_concurrency"`
			}
			if json.Unmarshal(raw, &probe) != nil {
				continue
			}
			if probe.BatchSize > 0 && (minBatch == 0 || probe.BatchSize < minBatch) {
				minBatch = probe.BatchSize
			}
			if probe.HTTPBatchConcurrency > 0 && (minConcur == 0 || probe.HTTPBatchConcurrency < minConcur) {
				minConcur = probe.HTTPBatchConcurrency
			}
		}
		if batchSize <= 0 {
			batchSize = minBatch
		}
		if concurrency <= 0 {
			concurrency = minConcur
		}
	}
	return clampTargetPageSize(batchSize), clampHTTPBatchConcurrency(concurrency)
}

// decodeTargets parses the host-provided config and returns all unique camera
// targets in order. A flat config yields its inline host; a plugin_inputs
// envelope merges its template over the defaults and yields every resolvable
// device item in inputs[].items[] (falling back to the template host), so one
// plugin assignment manages an entire batch of AXIS cameras. cfg.Host is the
// first target.
func decodeTargets(raw []byte) (Config, axisTargetBatch, error) {
	cfg := defaultConfig()
	var targets []axisTarget
	var err error
	fleet := looksLikePluginInputs(raw)
	if len(strings.TrimSpace(string(raw))) > 0 {
		if fleet {
			targets, err = applyPluginInputs(raw, &cfg)
		} else {
			err = json.Unmarshal(raw, &cfg)
		}
	}
	normalizeTimeout(&cfg)
	if err != nil {
		return cfg, axisTargetBatch{}, err
	}

	cfg.Host = strings.TrimSpace(cfg.Host)
	if len(targets) > 0 {
		cfg.Host = targets[0].Host
	} else if cfg.Host != "" {
		targets = []axisTarget{{Host: cfg.Host}}
	}
	batch := newAxisTargetBatch(targets, cfg)
	batch.fleet = fleet
	return cfg, batch, nil
}

// applyPluginInputs merges the envelope template over the defaulted config and
// returns the envelope's device targets.
func applyPluginInputs(raw []byte, cfg *Config) ([]axisTarget, error) {
	var env pluginInputsEnvelope
	if err := json.Unmarshal(raw, &env); err != nil {
		return nil, err
	}
	if len(env.Template) > 0 {
		if err := json.Unmarshal(env.Template, cfg); err != nil {
			return nil, err
		}
	}
	return targetsFromEnvelopeItems(env.Inputs, *cfg), nil
}

// targetsFromEnvelopeItems returns all deduplicated device targets across
// envelope input groups, preserving order and preferring the `devices` entity
// when named.
func targetsFromEnvelopeItems(inputs []pluginInputGroup, baseCfg Config) []axisTarget {
	seen := make(map[string]struct{})
	var targets []axisTarget
	for _, group := range inputs {
		entity := strings.TrimSpace(group.Entity)
		if entity != "" && !strings.EqualFold(entity, "devices") {
			continue
		}
		for _, item := range group.Items {
			target := item.toTarget()
			if target.Host == "" {
				continue
			}
			key := strings.ToLower(axisTargetEndpoint(baseCfg, target))
			if _, exists := seen[key]; exists {
				continue
			}
			seen[key] = struct{}{}
			targets = append(targets, target)
		}
	}
	return targets
}

// hostFromRelaySourceURL extracts the host from an injected relay source URL
// (for example rtsp://10.0.0.5:554/axis-media/media.amp). Streaming plugins use
// this so media works when the agent injects only the relay object and no host
// envelope.
func hostFromRelaySourceURL(sourceURL string) string {
	sourceURL = strings.TrimSpace(sourceURL)
	if sourceURL == "" {
		return ""
	}
	parsed, err := url.Parse(sourceURL)
	if err != nil {
		return ""
	}
	return parsed.Hostname()
}

func looksLikePluginInputs(raw []byte) bool {
	if len(raw) == 0 {
		return false
	}
	var probe struct {
		Schema string            `json:"schema"`
		Inputs []json.RawMessage `json:"inputs"`
	}
	if err := json.Unmarshal(raw, &probe); err != nil {
		return false
	}
	return strings.TrimSpace(probe.Schema) == sdk.PluginInputsSchemaV1 || len(probe.Inputs) > 0
}

// normalizeTimeout resolves the effective request timeout string consumed by the
// SDK HTTP client. timeout_ms (canonical, from the materializer) wins; otherwise
// the legacy timeout string is kept; otherwise a 10s default is applied.
func normalizeTimeout(cfg *Config) {
	if cfg.TimeoutMS > 0 {
		cfg.Timeout = strconv.Itoa(cfg.TimeoutMS) + "ms"
		return
	}
	if strings.TrimSpace(cfg.Timeout) == "" {
		cfg.Timeout = "10s"
	}
}

// axisHTTPBaseHost returns the host[:port] target for VAPIX HTTP/HTTPS calls.
// An explicit port embedded in cfg.Host wins; otherwise a non-default http_port
// is appended using net.JoinHostPort so IPv6 literals are bracketed properly.
func axisHTTPBaseHost(cfg Config) string {
	host := strings.TrimSpace(cfg.Host)
	if host == "" {
		return host
	}
	if _, _, err := net.SplitHostPort(host); err == nil {
		return host
	}
	if cfg.HTTPPort <= 0 {
		return host
	}
	scheme, err := cfg.NormalizedScheme()
	if err != nil {
		scheme = "https"
	}
	defaultPort := defaultAxisHTTPSPort
	if scheme == "http" {
		defaultPort = defaultAxisHTTPPort
	}
	if cfg.HTTPPort == defaultPort {
		return host
	}
	return net.JoinHostPort(strings.Trim(host, "[]"), strconv.Itoa(cfg.HTTPPort))
}

// axisRTSPHost returns the RTSP host, stripping any HTTP/HTTPS port from
// cfg.Host and appending the configured rtsp_port only when it is non-standard
// (RTSP omits the port for the default 554).
func axisRTSPHost(cfg Config) string {
	host := stripHostPort(cfg.Host)
	if host == "" {
		return host
	}
	if cfg.RTSPPort > 0 && cfg.RTSPPort != defaultAxisRTSPPort {
		return net.JoinHostPort(host, strconv.Itoa(cfg.RTSPPort))
	}
	if strings.Contains(host, ":") {
		return "[" + host + "]"
	}
	return host
}

func stripHostPort(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(raw); err == nil {
		return strings.TrimSpace(host)
	}
	return strings.Trim(raw, "[]")
}

func firstNonBlank(values ...string) string {
	for _, value := range values {
		if trimmed := strings.TrimSpace(value); trimmed != "" {
			return trimmed
		}
	}
	return ""
}
