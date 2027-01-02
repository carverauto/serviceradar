package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const checkARI, checkPrometheus = "ari", "prometheus"

type Config struct {
	Host                 string   `json:"host"`
	Checks               []string `json:"checks,omitempty"`
	SIPPort              int      `json:"sip_port,omitempty"`
	WSSPort              int      `json:"wss_port,omitempty"`
	WSSPath              string   `json:"wss_path,omitempty"`
	ARIBaseURL           string   `json:"ari_base_url,omitempty"`
	PrometheusURL        string   `json:"prometheus_url,omitempty"`
	Username             string   `json:"username,omitempty"`
	PasswordSecretRef    string   `json:"password_secret_ref,omitempty"`
	Password             string   `json:"password,omitempty"`
	ARIUsername          string   `json:"ari_username,omitempty"`
	ARIPasswordSecretRef string   `json:"ari_password_secret_ref,omitempty"`
	ARIPassword          string   `json:"ari_password,omitempty"`
	AllowUnauthorizedSIP bool     `json:"allow_unauthorized_sip,omitempty"`
	InsecureSkipVerify   bool     `json:"insecure_skip_verify,omitempty"`
	TimeoutMS            *int     `json:"timeout_ms,omitempty"`
	WarnMS               *float64 `json:"warn_ms,omitempty"`
	CritMS               *float64 `json:"crit_ms,omitempty"`
	EmitTelemetry        *bool    `json:"emit_telemetry,omitempty"`
	DeviceID             string   `json:"device_id,omitempty"`
}

//export run_check
func run_check() {
	_ = sdk.Execute(func() (*sdk.Result, error) {
		var prime, cfg Config
		var raw json.RawMessage
		var env struct {
			Schema   string
			Template json.RawMessage
		}
		_ = json.Unmarshal([]byte(`{"host":"a","checks":["sip_wss"],"sip_port":5060,"wss_port":8089,"wss_path":"/ws","timeout_ms":8000}`), &prime)
		if err := sdk.LoadConfig(&raw); err != nil {
			return sdk.Unknown("Configuration error: failed to load config: " + err.Error()), nil
		}
		if json.Unmarshal(raw, &env) == nil && strings.TrimSpace(env.Schema) == sdk.PluginInputsSchemaV1 {
			raw = env.Template
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			return sdk.Unknown(scrubSecrets("Configuration error: invalid JSON config: "+err.Error(), cfg)), nil
		}
		return runAsteriskCheck(cfg, defaultProbeDeps()), nil
	})
}

func normalizeConfig(cfg *Config) (int, error) {
	if cfg.SIPPort == 0 {
		cfg.SIPPort = 5060
	}
	if cfg.WSSPort == 0 {
		cfg.WSSPort = 8089
	}
	timeout := 8000
	if cfg.TimeoutMS != nil {
		timeout = min(max(*cfg.TimeoutMS, 500), 8000)
	}
	if cfg.Host = strings.TrimSpace(cfg.Host); cfg.Host == "" || strings.ContainsAny(cfg.Host, "\r\n\t <>@/?#;\\") {
		return 0, strErr("host is required and must not contain unsafe characters")
	} else if cfg.SIPPort < 1 || cfg.SIPPort > 65535 || cfg.WSSPort < 1 || cfg.WSSPort > 65535 {
		return 0, strErr("ports must be between 1 and 65535")
	} else if cfg.WSSPath = "/" + strings.TrimPrefix(firstNonEmpty(cfg.WSSPath, "/ws"), "/"); strings.ContainsAny(cfg.WSSPath, "\r\n\t <>;@") {
		return 0, strErr("wss_path contains invalid characters")
	} else if (strings.TrimSpace(cfg.PasswordSecretRef) != "" && cfg.Password == "") || (strings.TrimSpace(cfg.ARIPasswordSecretRef) != "" && cfg.ARIPassword == "") {
		return 0, strErr("configured credential reference was not resolved")
	}
	for _, f := range [][2]string{{cfg.ARIBaseURL, "ari_base_url"}, {cfg.PrometheusURL, "prometheus_url"}} {
		if raw := strings.TrimSpace(f[0]); raw != "" {
			if u, err := url.Parse(raw); err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || u.User != nil || (f[1] == "ari_base_url" && (u.RawQuery != "" || u.ForceQuery || u.Fragment != "")) {
				return 0, strErr(f[1] + " must be a valid credential-free http(s) URL")
			}
		}
	}
	if len(cfg.Checks) == 0 {
		cfg.Checks = []string{"sip_wss"}
	}
	for seen, i := map[string]bool{}, 0; i < len(cfg.Checks); i++ {
		if c := cfg.Checks[i]; (c != "sip_wss" && c != "sip_tcp" && c != checkARI && c != checkPrometheus) || seen[c] {
			return 0, strErr("invalid or duplicate check: " + c)
		}
		seen[cfg.Checks[i]] = true
	}
	return timeout, nil
}
func runAsteriskCheck(cfg Config, deps probeDeps) *sdk.Result {
	timeout, err := normalizeConfig(&cfg)
	if err != nil {
		return sdk.Unknown(scrubSecrets("Configuration error: "+err.Error(), cfg))
	}
	deadline, outcomes, allSecrets, healthySIP := deps.now().Add(time.Duration(timeout)*time.Millisecond), make([]probeOutcome, 0, len(cfg.Checks)), []string(nil), false
	applyThresholds := func(out *probeOutcome) {
		if out.HasRTT && cfg.CritMS != nil && out.RTTMS >= *cfg.CritMS {
			out.Status = string(worstStatus(sdk.Status(out.Status), sdk.StatusCritical))
		} else if out.HasRTT && cfg.WarnMS != nil && out.RTTMS >= *cfg.WarnMS {
			out.Status = string(worstStatus(sdk.Status(out.Status), sdk.StatusWarning))
		}
	}
	for _, check := range cfg.Checks {
		out := runSingleCheck(check, cfg, deadline, deps)
		if !out.degrad {
			applyThresholds(&out)
			healthySIP = healthySIP || ((check == "sip_wss" || check == "sip_tcp") && out.Status == string(sdk.StatusOK))
		}
		allSecrets, outcomes = append(allSecrets, out.secrets...), append(outcomes, out)
	}
	overall, primary := sdk.StatusOK, &outcomes[0]
	parts, table := make([]string, 0, len(outcomes)), make(map[string]string, len(outcomes))
	sc := func(s string) string { return scrubSecrets(s, cfg, allSecrets...) }
	for i := range outcomes {
		out := &outcomes[i]
		if out.degrad {
			if healthySIP {
				out.Status = string(sdk.StatusWarning)
			}
			applyThresholds(out)
		}
		out.Summary, out.Server, out.Allow, out.Supported, out.ARIVersion = sc(out.Summary), sc(out.Server), sc(out.Allow), sc(out.Supported), sc(out.ARIVersion)
		overall, parts, table[out.Check] = worstStatus(overall, sdk.Status(out.Status)), append(parts, out.Summary), out.Status+" | "+out.Summary
		if out.HasRTT && (!primary.HasRTT || (out.SIPStatus != 0 && primary.SIPStatus == 0)) {
			primary = out
		}
	}
	if cfg.EmitTelemetry == nil || *cfg.EmitTelemetry {
		emitAsteriskTelemetry(cfg, outcomes, deps.now(), allSecrets)
	}
	tone, lbl, key := strings.ToLower(string(overall)), "Probe RTT", "probe_rtt_ms"
	res := sdk.NewResult().WithStatus(overall).WithSummary(strings.Join(parts, "; ")).WithLabel("check", primary.Check).WithStatCard("Status", string(overall), tone).WithTable(table, "full")
	if primary.Server != "" {
		res.WithLabel("server", primary.Server)
	}
	if primary.SIPStatus != 0 {
		res.WithLabel("sip_status", strconv.Itoa(primary.SIPStatus))
		lbl, key = "SIP RTT", "sip_rtt_ms"
	}
	if primary.HasRTT {
		res.WithStatCard(lbl, fmt.Sprintf("%.1f ms", primary.RTTMS), tone).WithPerfdata(fmt.Sprintf("%s=%.2f;;;;", key, primary.RTTMS))
	}
	if b, err := json.Marshal(outcomes); err == nil {
		res.WithDetails(string(b))
	}
	return res
}
func emitAsteriskTelemetry(cfg Config, outcomes []probeOutcome, now time.Time, secrets []string) {
	ts, metrics := uint64(now.UTC().UnixNano()), make([]sdk.Metric, 0, len(outcomes)*2)
	add := func(name, unit string, val float64, attrs ...sdk.MetricStringMapEntry) {
		metrics = append(metrics, sdk.Metric{Name: name, MetricType: "gauge", Kind: sdk.MetricKindGauge, Unit: unit, Points: []sdk.MetricPoint{{Value: val, ObservedAtUnixNano: ts, Attributes: attrs}}})
	}
	for _, out := range outcomes {
		up, ca := 0.0, sdk.MetricStringMapEntry{Key: "check", Value: out.Check}
		if out.Up && out.Status != string(sdk.StatusCritical) {
			up = 1.0
		}
		add("asterisk.probe.up", "1", up, ca)
		if out.HasRTT && out.SIPStatus != 0 {
			add("asterisk.sip.rtt_ms", "ms", out.RTTMS, ca, sdk.MetricStringMapEntry{Key: "transport", Value: out.Transport}, sdk.MetricStringMapEntry{Key: "status_code", Value: strconv.Itoa(out.SIPStatus)})
		}
		if out.Endpoints != nil && out.Online != nil {
			add("asterisk.ari.endpoints_total", "1", float64(*out.Endpoints), ca)
			add("asterisk.ari.endpoints_online", "1", float64(*out.Online), ca)
		}
	}
	var id [16]byte
	for i, ms := 5, max(now.UTC().UnixMilli(), 0); i >= 0; i-- {
		id[i], ms = byte(ms), ms>>8
	}
	sum := sha256.Sum256([]byte(fmt.Sprintf("plugin:asterisk|%s|%s|%s|%d", cfg.Host, strings.TrimSpace(cfg.DeviceID), strings.Join(cfg.Checks, ","), ts)))
	copy(id[6:], sum[:10])
	id[6], id[8] = (id[6]&0x0f)|0x70, (id[8]&0x3f)|0x80
	eventID := fmt.Sprintf("%x-%x-%x-%x-%x", id[0:4], id[4:6], id[6:8], id[8:10], id[10:16])
	if err := sdk.EmitTelemetry(sdk.TelemetryBatch{Source: sdk.TelemetrySource{SourceType: "wasm_plugin", SourceInstance: cfg.Host}, Records: []sdk.TelemetryRecord{sdk.NewServiceRadarMetricTelemetryRecordFromBatch(eventID, sdk.MetricBatch{SchemaVersion: sdk.MetricEnvelopeSchemaVersion, EmittedAtUnixNano: ts, Metrics: metrics, Resource: sdk.MetricResource{ServiceName: "asterisk", ServiceType: "pbx", TargetDeviceIP: cfg.Host, DeviceID: strings.TrimSpace(cfg.DeviceID)}, IngestIdentity: sdk.MetricIngestIdentity{Source: "plugin:asterisk", PayloadKind: sdk.MetricEnvelopeSchemaVersion, ProducerID: "asterisk", ProducerKind: "wasm_plugin"}})}}); err != nil {
		sdk.Log.Warn(scrubSecrets("emit_telemetry failed: "+err.Error(), cfg, secrets...))
	}
}
func worstStatus(a, b sdk.Status) sdk.Status {
	for _, s := range []sdk.Status{sdk.StatusCritical, sdk.StatusWarning, sdk.StatusUnknown} {
		if a == s || b == s {
			return s
		}
	}
	return sdk.StatusOK
}
func firstNonEmpty(a, b string) string {
	if a = strings.TrimSpace(a); a != "" {
		return a
	}
	return strings.TrimSpace(b)
}
func scrubSecrets(s string, cfg Config, extra ...string) string {
	list := append([]string(nil), extra...)
	for _, p := range [][2]string{{strings.TrimSpace(cfg.Username), cfg.Password}, {strings.TrimSpace(cfg.ARIUsername), cfg.ARIPassword}} {
		if p[1] != "" {
			b64 := base64.StdEncoding.EncodeToString([]byte(p[0] + ":" + p[1]))
			list = append(list, p[1], "Basic "+b64, b64, strings.TrimSpace(p[1]))
		}
	}
	sort.Slice(list, func(i, j int) bool { return len(list[i]) > len(list[j]) })
	for _, sec := range list {
		if sec != "" {
			s = strings.ReplaceAll(s, sec, "[REDACTED]")
		}
	}
	return s
}
func main() {}
