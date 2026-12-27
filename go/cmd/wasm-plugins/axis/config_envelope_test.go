package main

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestDecodeConfigFlatConfig(t *testing.T) {
	raw := []byte(`{
		"host": "10.0.0.5",
		"scheme": "http",
		"username": "root",
		"timeout_ms": 15000
	}`)

	cfg, err := decodeConfig(raw)
	if err != nil {
		t.Fatalf("decodeConfig error: %v", err)
	}
	if cfg.Host != "10.0.0.5" {
		t.Fatalf("expected host 10.0.0.5, got %q", cfg.Host)
	}
	if cfg.Scheme != "http" {
		t.Fatalf("expected scheme http (explicit override), got %q", cfg.Scheme)
	}
	if cfg.Timeout != "15000ms" {
		t.Fatalf("expected timeout 15000ms, got %q", cfg.Timeout)
	}
	if !cfg.DiscoverStreams {
		t.Fatalf("expected discover_streams default true")
	}
	if cfg.RTSPPort != defaultAxisRTSPPort {
		t.Fatalf("expected default rtsp_port %d, got %d", defaultAxisRTSPPort, cfg.RTSPPort)
	}
}

func TestDecodeConfigDefaultSchemeHTTPS(t *testing.T) {
	cfg, err := decodeConfig([]byte(`{"host": "10.0.0.5"}`))
	if err != nil {
		t.Fatalf("decodeConfig error: %v", err)
	}
	if cfg.Scheme != "https" {
		t.Fatalf("expected default scheme https, got %q", cfg.Scheme)
	}
	if cfg.Timeout != "10s" {
		t.Fatalf("expected fallback timeout 10s, got %q", cfg.Timeout)
	}
}

func TestDecodeConfigPluginInputsInjectsHostFromItemIP(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"policy_id": "pol-1",
		"policy_version": 1,
		"agent_id": "agent-1",
		"generated_at": "2026-06-30T00:00:00Z",
		"template": {
			"scheme": "https",
			"timeout_ms": 30000,
			"username": "root",
			"password": "secret",
			"password_secret_ref": "network-credential:abc",
			"rtsp_port": 8554
		},
		"inputs": [
			{
				"name": "targets",
				"entity": "devices",
				"query": "show devices",
				"chunk_index": 0,
				"chunk_total": 1,
				"chunk_hash": "hash",
				"items": [
					{"uid": "cam-1", "ip": "10.0.0.7", "hostname": "axis-1"}
				]
			}
		]
	}`)

	cfg, err := decodeConfig(raw)
	if err != nil {
		t.Fatalf("decodeConfig error: %v", err)
	}
	if cfg.Host != "10.0.0.7" {
		t.Fatalf("expected host injected from item ip, got %q", cfg.Host)
	}
	if cfg.Scheme != "https" {
		t.Fatalf("expected scheme https from template, got %q", cfg.Scheme)
	}
	if cfg.Timeout != "30000ms" {
		t.Fatalf("expected timeout 30000ms from template timeout_ms, got %q", cfg.Timeout)
	}
	if cfg.Username != "root" || cfg.Password != "secret" {
		t.Fatalf("expected credentials applied from template, got user=%q pass=%q", cfg.Username, cfg.Password)
	}
	if cfg.PasswordSecretRef != "network-credential:abc" {
		t.Fatalf("expected password_secret_ref applied, got %q", cfg.PasswordSecretRef)
	}
	if cfg.RTSPPort != 8554 {
		t.Fatalf("expected rtsp_port 8554 from template, got %d", cfg.RTSPPort)
	}
	if !cfg.DiscoverStreams {
		t.Fatalf("expected discover_streams default preserved")
	}
	if cfg.EventSources != "events" {
		t.Fatalf("expected default event_sources 'events' preserved, got %q", cfg.EventSources)
	}
}

func TestDecodeConfigPluginInputsFallsBackToHostname(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"inputs": [
			{"entity": "devices", "items": [{"uid": "cam-2", "hostname": "axis.local"}]}
		]
	}`)

	cfg, err := decodeConfig(raw)
	if err != nil {
		t.Fatalf("decodeConfig error: %v", err)
	}
	if cfg.Host != "axis.local" {
		t.Fatalf("expected host from hostname, got %q", cfg.Host)
	}
}

func TestDecodeStreamConfigDerivesHostFromRelaySourceURL(t *testing.T) {
	raw := []byte(`{
		"scheme": "https",
		"relay": {"source_url": "rtsp://10.0.0.9:554/axis-media/media.amp"}
	}`)

	stream, err := decodeStreamConfig(raw)
	if err != nil {
		t.Fatalf("decodeStreamConfig error: %v", err)
	}
	if stream.Host != "10.0.0.9" {
		t.Fatalf("expected host derived from relay source_url, got %q", stream.Host)
	}
	if stream.Relay.SourceURL != "rtsp://10.0.0.9:554/axis-media/media.amp" {
		t.Fatalf("expected relay source_url preserved, got %q", stream.Relay.SourceURL)
	}
}

func TestDecodeStreamConfigEnvelopeHostBeatsRelay(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"inputs": [
			{"entity": "devices", "items": [{"ip": "10.0.0.7"}]}
		],
		"relay": {"source_url": "rtsp://10.0.0.9:554/axis-media/media.amp"}
	}`)

	stream, err := decodeStreamConfig(raw)
	if err != nil {
		t.Fatalf("decodeStreamConfig error: %v", err)
	}
	if stream.Host != "10.0.0.7" {
		t.Fatalf("expected per-target envelope host to win, got %q", stream.Host)
	}
}

func TestAxisHTTPBaseHost(t *testing.T) {
	cases := []struct {
		host     string
		scheme   string
		httpPort int
		want     string
	}{
		{"10.0.0.5", "https", 0, "10.0.0.5"},
		{"10.0.0.5", "https", 443, "10.0.0.5"},
		{"10.0.0.5", "https", 8443, "10.0.0.5:8443"},
		{"10.0.0.5", "http", 80, "10.0.0.5"},
		{"10.0.0.5", "http", 8080, "10.0.0.5:8080"},
		{"10.0.0.5:8443", "https", 9443, "10.0.0.5:8443"},
		{"", "https", 8443, ""},
	}
	for _, tc := range cases {
		cfg := Config{HTTPPort: tc.httpPort}
		cfg.Host = tc.host
		cfg.Scheme = tc.scheme
		if got := axisHTTPBaseHost(cfg); got != tc.want {
			t.Errorf("axisHTTPBaseHost(host=%q scheme=%q port=%d) = %q, want %q", tc.host, tc.scheme, tc.httpPort, got, tc.want)
		}
	}
}

func TestAxisRTSPHost(t *testing.T) {
	cases := []struct {
		host string
		port int
		want string
	}{
		{"10.0.0.5", 0, "10.0.0.5"},
		{"10.0.0.5", defaultAxisRTSPPort, "10.0.0.5"},
		{"10.0.0.5", 8554, "10.0.0.5:8554"},
		{"10.0.0.5:8443", 0, "10.0.0.5"},
		{"10.0.0.5:8443", 8554, "10.0.0.5:8554"},
		{"", 8554, ""},
	}
	for _, tc := range cases {
		cfg := Config{RTSPPort: tc.port}
		cfg.Host = tc.host
		if got := axisRTSPHost(cfg); got != tc.want {
			t.Errorf("axisRTSPHost(host=%q port=%d) = %q, want %q", tc.host, tc.port, got, tc.want)
		}
	}
}

func TestBuildAxisStreamSourceURLAppendsNonStandardRTSPPort(t *testing.T) {
	cfg := StreamConfig{Config: Config{RTSPPort: 8554}}
	cfg.Host = "10.0.0.5"

	got := buildAxisStreamSourceURL(cfg)
	want := "rtsp://10.0.0.5:8554/axis-media/media.amp"
	if got != want {
		t.Fatalf("expected %q, got %q", want, got)
	}
}

func TestHostFromRelaySourceURL(t *testing.T) {
	cases := map[string]string{
		"rtsp://10.0.0.9:554/axis-media/media.amp": "10.0.0.9",
		"rtsp://axis.local/axis-media/media.amp":   "axis.local",
		"":                                         "",
	}
	for input, want := range cases {
		if got := hostFromRelaySourceURL(input); got != want {
			t.Errorf("hostFromRelaySourceURL(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestResolveTargetConfigRuleBindingsAndOverrides(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"template": {
			"scheme": "https",
			"timeout_ms": 12000,
			"rule_bindings": {
				"rule-alpha": {
					"credential_rule_id": "rule-alpha",
					"username": "user-alpha",
					"password": "synth-pass-alpha",
					"password_secret_ref": "credentialref:network-credential-secret:00000000-0000-4000-8000-000000000001",
					"scheme": "https",
					"http_port": 8443,
					"rtsp_port": 8554,
					"timeout_ms": 15000,
					"insecure_skip_verify": true,
					"event_mode": "mqtt_push",
					"manage_camera_mqtt_config": true,
					"mqtt_broker_host": "mqtt-alpha.example.test"
				},
				"rule-beta": {
					"username": "user-beta",
					"password": "synth-pass-beta",
					"scheme": "http",
					"http_port": 8080,
					"rtsp_port": 554,
					"timeout_ms": 9000,
					"insecure_skip_verify": false
				}
			}
		},
		"inputs": [{
			"entity": "devices",
			"items": [
				{"uid": "sr:cam-1", "ip": "192.0.2.10", "credential_rule_id": "rule-alpha"},
				{"uid": "sr:cam-2", "ip": "198.51.100.20", "credential_rule_id": "rule-beta"},
				{"uid": "sr:cam-3", "ip": "192.0.2.30", "credential_rule_id": "rule-missing"}
			]
		}]
	}`)

	baseCfg, batch, err := decodeTargets(raw)
	if err != nil {
		t.Fatalf("decodeTargets error: %v", err)
	}
	if len(batch.Targets) != 3 {
		t.Fatalf("targets = %d, want 3", len(batch.Targets))
	}

	cam1, err := resolveTargetConfig(baseCfg, batch.Targets[0])
	if err != nil {
		t.Fatalf("resolveTargetConfig(cam1) error: %v", err)
	}
	if cam1.Host != "192.0.2.10" || cam1.Username != "user-alpha" || cam1.Password != "synth-pass-alpha" {
		t.Fatalf("cam1 credentials/host = %+v", cam1)
	}
	if cam1.HTTPPort != 8443 || cam1.RTSPPort != 8554 || cam1.Timeout != "15000ms" || !cam1.InsecureSkipVerify {
		t.Fatalf("cam1 transport overrides = http:%d rtsp:%d timeout:%q skip:%v", cam1.HTTPPort, cam1.RTSPPort, cam1.Timeout, cam1.InsecureSkipVerify)
	}
	if cam1.EventMode != "mqtt_push" || !cam1.ManageCameraMQTTConfig || cam1.MQTTBrokerHost != "mqtt-alpha.example.test" {
		t.Fatalf("cam1 mqtt overrides = mode:%q manage:%v host:%q", cam1.EventMode, cam1.ManageCameraMQTTConfig, cam1.MQTTBrokerHost)
	}

	cam2, err := resolveTargetConfig(baseCfg, batch.Targets[1])
	if err != nil {
		t.Fatalf("resolveTargetConfig(cam2) error: %v", err)
	}
	if cam2.Host != "198.51.100.20" || cam2.Username != "user-beta" || cam2.Password != "synth-pass-beta" {
		t.Fatalf("cam2 credentials/host = %+v", cam2)
	}
	if cam2.Scheme != "http" || cam2.HTTPPort != 8080 || cam2.RTSPPort != 554 || cam2.Timeout != "9000ms" || cam2.InsecureSkipVerify {
		t.Fatalf("cam2 rule transport settings = scheme:%q http:%d rtsp:%d timeout:%q skip:%v", cam2.Scheme, cam2.HTTPPort, cam2.RTSPPort, cam2.Timeout, cam2.InsecureSkipVerify)
	}
	if cam2.CredentialRuleID != "rule-beta" {
		t.Fatalf("cam2 credential_rule_id = %q, want rule-beta", cam2.CredentialRuleID)
	}

	if _, err := resolveTargetConfig(baseCfg, batch.Targets[2]); err == nil {
		t.Fatal("expected error for missing rule_bindings entry")
	} else if strings.Contains(err.Error(), "synth-pass") {
		t.Fatalf("missing rule error leaked secret: %v", err)
	}
}

func TestResolveTargetConfigBackwardCompatibleWhenRuleBindingsAbsent(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"template": {
			"scheme": "https",
			"username": "legacy-user",
			"password": "synth-legacy-password",
			"timeout_ms": 20000
		},
		"inputs": [{
			"entity": "devices",
			"items": [
				{"uid": "sr:cam-1", "ip": "192.0.2.40", "credential_rule_id": "rule-legacy"}
			]
		}]
	}`)

	baseCfg, batch, err := decodeTargets(raw)
	if err != nil {
		t.Fatalf("decodeTargets error: %v", err)
	}
	resolved, err := resolveTargetConfig(baseCfg, batch.Targets[0])
	if err != nil {
		t.Fatalf("resolveTargetConfig error: %v", err)
	}
	if resolved.Host != "192.0.2.40" || resolved.Username != "legacy-user" || resolved.Password != "synth-legacy-password" || resolved.Timeout != "20000ms" {
		t.Fatalf("legacy fallback config mismatch: %+v", resolved)
	}
}

func TestDecodeStreamConfigSelectsMatchingRuleBindingByRelayHost(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"template": {
			"rule_bindings": {
				"rule-a": {"username": "user-a", "password": "synth-pass-a", "rtsp_port": 554},
				"rule-b": {"username": "user-b", "password": "synth-pass-b", "rtsp_port": 8554}
			}
		},
		"inputs": [{
			"entity": "devices",
			"items": [
				{"uid": "sr:cam-a", "ip": "192.0.2.10", "credential_rule_id": "rule-a"},
				{"uid": "sr:cam-b", "ip": "198.51.100.11", "credential_rule_id": "rule-b"}
			]
		}],
		"relay": {"source_url": "rtsp://198.51.100.11:8554/axis-media/media.amp"}
	}`)

	stream, err := decodeStreamConfig(raw)
	if err != nil {
		t.Fatalf("decodeStreamConfig error: %v", err)
	}
	if stream.Host != "198.51.100.11" || stream.Username != "user-b" || stream.Password != "synth-pass-b" || stream.RTSPPort != 8554 {
		t.Fatalf("stream config = host:%q user:%q rtsp:%d, want rule-b target", stream.Host, stream.Username, stream.RTSPPort)
	}
}

func consolidatedStreamEnvelope(t *testing.T, items []any, delivery string, relayURL string) []byte {
	t.Helper()
	input := map[string]any{"name": "targets", "entity": "devices", "items": items}
	if delivery != "" {
		input["delivery"] = delivery
		input["item_count"] = 3
	}
	raw, err := json.Marshal(map[string]any{
		"schema": "serviceradar.plugin_inputs.v1",
		"template": map[string]any{
			"rule_bindings": map[string]any{
				"rule-a": map[string]any{"username": "user-a", "password": "synth-pass-a"},
				"rule-b": map[string]any{"username": "user-b", "password": "synth-pass-b"},
			},
		},
		"inputs": []any{input},
		"relay":  map[string]any{"source_url": relayURL},
	})
	if err != nil {
		t.Fatalf("marshal stream envelope: %v", err)
	}
	return raw
}

func TestDecodeStreamConfigResolvesPagedConsolidatedTargetByRelayHost(t *testing.T) {
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler([]map[string]any{
			{"uid": "sr:cam-a", "ip": "192.0.2.10", "credential_rule_id": "rule-a"},
			{"uid": "sr:cam-b", "ip": "198.51.100.11", "credential_rule_id": "rule-b"},
			{"uid": "sr:cam-c", "ip": "198.51.100.12", "credential_rule_id": "rule-a"},
		}),
	})

	raw := consolidatedStreamEnvelope(t, []any{}, "paginated", "rtsp://198.51.100.11:554/axis-media/media.amp")

	stream, err := decodeStreamConfig(raw)
	if err != nil {
		t.Fatalf("decodeStreamConfig error: %v", err)
	}
	if stream.Host != "198.51.100.11" || stream.Username != "user-b" || stream.Password != "synth-pass-b" {
		t.Fatalf("stream config = host:%q user:%q, want the paged rule-b camera", stream.Host, stream.Username)
	}
}

func TestDecodeStreamConfigRejectsUnmatchedConsolidatedRelayHost(t *testing.T) {
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler([]map[string]any{
			{"uid": "sr:cam-a", "ip": "192.0.2.10", "credential_rule_id": "rule-a"},
		}),
	})

	cases := map[string][]byte{
		"inline": consolidatedStreamEnvelope(t, []any{
			map[string]any{"uid": "sr:cam-a", "ip": "192.0.2.10", "credential_rule_id": "rule-a"},
		}, "", "rtsp://203.0.113.99:554/axis-media/media.amp"),
		"paged": consolidatedStreamEnvelope(t, []any{}, "paginated", "rtsp://203.0.113.99:554/axis-media/media.amp"),
	}

	for name, raw := range cases {
		t.Run(name, func(t *testing.T) {
			stream, err := decodeStreamConfig(raw)
			if !errors.Is(err, errStreamTargetNotFound) {
				t.Fatalf("decodeStreamConfig error = %v, want errStreamTargetNotFound", err)
			}
			if stream.Host != "" || stream.Username != "" || stream.Password != "" {
				t.Fatalf("unmatched relay must not yield a camera or credentials, got host:%q user:%q", stream.Host, stream.Username)
			}
		})
	}
}

func TestDecodeStreamConfigMatchesRelayHostOnlyAgainstTargetAddresses(t *testing.T) {
	aliased := map[string]any{
		"uid": "relay01.example.com", "ip": "192.0.2.10", "hostname": "relay01.example.com",
		"serial": "RELAY01", "credential_rule_id": "rule-a",
	}
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler([]map[string]any{aliased}),
	})

	relayURL := "rtsp://relay01.example.com:554/axis-media/media.amp"
	cases := map[string][]byte{
		"inline": consolidatedStreamEnvelope(t, []any{aliased}, "", relayURL),
		"paged":  consolidatedStreamEnvelope(t, []any{}, "paginated", relayURL),
	}

	for name, raw := range cases {
		t.Run(name, func(t *testing.T) {
			stream, err := decodeStreamConfig(raw)
			if !errors.Is(err, errStreamTargetNotFound) {
				t.Fatalf("decodeStreamConfig error = %v, want errStreamTargetNotFound", err)
			}
			if stream.Username != "" || stream.Password != "" {
				t.Fatalf("a relay host matching only a camera identifier must not select its credentials, got user:%q", stream.Username)
			}
		})
	}
}

func TestDecodeStreamConfigMatchesRelayByRTSPPortOnASharedHost(t *testing.T) {
	items := []map[string]any{
		{"uid": "sr:cam-a", "ip": "192.0.2.45", "credential_rule_id": "rule-a"},
		{"uid": "sr:cam-b", "ip": "192.0.2.45", "credential_rule_id": "rule-b"},
		{"uid": "sr:cam-c", "ip": "192.0.2.45", "credential_rule_id": "rule-c"},
	}
	envelope := func(delivery, relayURL string) []byte {
		input := map[string]any{"name": "targets", "entity": "devices", "items": items}
		if delivery != "" {
			input["delivery"], input["item_count"], input["items"] = delivery, len(items), []any{}
		}
		raw, err := json.Marshal(map[string]any{
			"schema": "serviceradar.plugin_inputs.v1",
			"template": map[string]any{
				"batch_size": 1,
				"rule_bindings": map[string]any{
					"rule-a": map[string]any{"username": "user-a", "password": "synth-pass-a", "http_port": 8443, "rtsp_port": 8554},
					"rule-b": map[string]any{"username": "user-b", "password": "synth-pass-b", "http_port": 9443, "rtsp_port": 9554},
					"rule-c": map[string]any{"username": "user-c", "password": "synth-pass-c", "http_port": 7443, "rtsp_port": 8554},
				},
			},
			"inputs": []any{input},
			"relay":  map[string]any{"source_url": relayURL},
		})
		if err != nil {
			t.Fatalf("marshal stream envelope: %v", err)
		}
		return raw
	}

	for _, delivery := range []string{"", "paginated"} {
		t.Run("delivery="+delivery, func(t *testing.T) {
			if delivery != "" {
				installNativeHostABI(t, &nativeHostABIHooks{getTargetPage: paginatedTargetPageHandler(items)})
			}
			stream, err := decodeStreamConfig(envelope(delivery, "rtsp://192.0.2.45:9554/axis-media/media.amp"))
			if err != nil {
				t.Fatalf("decodeStreamConfig error: %v", err)
			}
			if stream.Username != "user-b" || stream.Password != "synth-pass-b" {
				t.Fatalf("relay on port 9554 got user %q, want the rule-b camera's credentials", stream.Username)
			}

			stream, err = decodeStreamConfig(envelope(delivery, "rtsp://192.0.2.45:8554/axis-media/media.amp"))
			if !errors.Is(err, errStreamTargetNotFound) || stream.Username != "" || stream.Password != "" {
				t.Fatalf("relay on port 8554, which two cameras share, = user %q, err %v; want no camera", stream.Username, err)
			}
		})
	}
}
