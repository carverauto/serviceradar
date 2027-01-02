package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func decodeTelemetryRecord(t *testing.T, raw []byte) (string, string) {
	t.Helper()
	var batch sdk.TelemetryBatch
	if err := json.Unmarshal(raw, &batch); err != nil {
		t.Fatalf("unmarshal TelemetryBatch: %v", err)
	}
	if len(batch.Records) != 1 {
		t.Fatalf("expected 1 telemetry record, got %d", len(batch.Records))
	}
	b64, ok := batch.Records[0].Payload.(string)
	if !ok {
		t.Fatalf("expected base64 string payload, got %T", batch.Records[0].Payload)
	}
	decoded, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		t.Fatalf("base64 decode telemetry payload: %v", err)
	}
	return batch.Records[0].EventID, string(decoded)
}

func assertValidUUIDv7(t *testing.T, id string) {
	t.Helper()
	if len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' {
		t.Fatalf("event_id %q is not hyphenated UUID format", id)
	}
	if id[14] != '7' || !strings.ContainsRune("89ab", rune(id[19])) {
		t.Fatalf("event_id %q does not have RFC 9562 UUIDv7 version/variant nibbles", id)
	}
	for i, r := range id {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			continue
		}
		if (r < '0' || r > '9') && (r < 'a' || r > 'f') {
			t.Fatalf("event_id %q contains non-lowercase-hex char %q", id, r)
		}
	}
}

func TestRunCheckLocalHost(t *testing.T) {
	t.Run("invalid configurations return UNKNOWN without telemetry", func(t *testing.T) {
		for _, raw := range []string{
			`{bad`,
			`{}`,
			`{"host":"pbx01.example.com","sip_port":70000}`,
			`{"host":"pbx01.example.com","checks":["sip_tls"]}`,
			`{"host":"pbx01.example.com\r\nX-Inject: 1"}`,
			`{"host":"pbx01.example.com","wss_path":"/ws\r\nX-Inject: 1"}`,
			`{"host":"pbx01.example.com","ari_base_url":"https://probe:url-secret@pbx01.example.com:8089"}`,
			`{"host":"pbx01.example.com","ari_base_url":"https://pbx01.example.com:8089?site=1"}`,
			`{"host":"pbx01.example.com","ari_base_url":"https://pbx01.example.com:8089#frag"}`,
			`{"host":"pbx01.example.com","prometheus_url":"https://probe:url-secret@pbx01.example.com:8089/metrics"}`,
			`{"host":"pbx01.example.com","checks":["sip_tcp","sip_tcp"]}`,
			`{"host":"pbx01.example.com","checks":["sip_wss"],"allow_unauthorized_sip":true,"username":"probe","password_secret_ref":"credentialref:network-credential-secret:01950000-0000-7000-8000-000000000001"}`,
			`{"host":"pbx01.example.com","checks":["ari"],"username":"probe","password":"` + rand.Text() + `","ari_password_secret_ref":"credentialref:network-credential-secret:01950000-0000-7000-8000-000000000002"}`,
		} {
			cap, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: []byte(raw)}, func() error { run_check(); return nil })
			if err != nil {
				t.Fatalf("RunLocalHost failed: %v", err)
			}
			var res sdk.Result
			if err := json.Unmarshal(cap.ResultJSON, &res); err != nil {
				t.Fatalf("unmarshal result: %v", err)
			}
			if res.Status != sdk.StatusUnknown || len(cap.TelemetryJSON) != 0 {
				t.Fatalf("expected UNKNOWN with zero telemetry for %s, got status=%s telemetry=%d", raw, res.Status, len(cap.TelemetryJSON))
			}
			if strings.Contains(string(cap.ResultJSON), "url-secret") {
				t.Fatalf("embedded URL credential leaked in error result: %s", string(cap.ResultJSON))
			}
		}
	})

	t.Run("plugin_inputs envelope unwrapping and ARI+Prometheus telemetry + scrubbing", func(t *testing.T) {
		pw := rand.Text()
		basicWant := "Basic " + base64.StdEncoding.EncodeToString([]byte("ariuser:"+pw))
		var gotAuth string
		cap, err := sdk.RunLocalHost(sdk.LocalHostOptions{
			ConfigJSON: []byte(`{"schema":"serviceradar.plugin_inputs.v1","template":{"host":"192.0.2.25","checks":["ari","prometheus"],"ari_base_url":"https://pbx01.example.com:8089","prometheus_url":"https://pbx01.example.com:8089/metrics?target=1","ari_username":"ariuser","ari_password":"` + pw + `","device_id":"dev-pbx-01"}}`),
			HTTPHandler: func(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				switch req.URL {
				case "https://pbx01.example.com:8089/ari/asterisk/info":
					gotAuth = req.Headers["Authorization"]
					return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"20.9.1"}}`)}, nil
				case "https://pbx01.example.com:8089/ari/endpoints":
					return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`[{"state":"online"},{"state":"online"},{"state":"offline"}]`)}, nil
				case "https://pbx01.example.com:8089/metrics?target=1":
					return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte("# HELP asterisk_channels_count Active channels\n# TYPE asterisk_channels_count gauge\nasterisk_channels_count {tech=\"PJSIP\"} 3\nasterisk_endpoints_count\t{tech=\"PJSIP\"} 6 1700000000000\n")}, nil
				default:
					return &sdk.HTTPResponse{Status: http.StatusNotFound}, nil
				}
			},
		}, func() error { run_check(); return nil })
		if err != nil {
			t.Fatalf("RunLocalHost failed: %v", err)
		}
		if gotAuth != basicWant {
			t.Fatalf("expected Basic auth header sent, got %q", gotAuth)
		}
		var res sdk.Result
		if err := json.Unmarshal(cap.ResultJSON, &res); err != nil {
			t.Fatalf("unmarshal result: %v", err)
		}
		if res.Status != sdk.StatusOK || !strings.Contains(res.Summary, "endpoints=2/3 online") || !strings.Contains(res.Summary, "2 samples") || !strings.Contains(res.Summary, "channels=3") || !strings.Contains(res.Summary, "endpoints=6") {
			t.Fatalf("unexpected ARI+Prometheus result: %+v", res)
		}
		if strings.Contains(res.Perfdata, "sip_rtt_ms") || !strings.Contains(res.Perfdata, "probe_rtt_ms=") {
			t.Fatalf("HTTP-only probes must emit probe_rtt_ms, not sip_rtt_ms: %q", res.Perfdata)
		}
		if strings.Contains(string(cap.ResultJSON), pw) || strings.Contains(string(cap.ResultJSON), strings.TrimPrefix(basicWant, "Basic ")) {
			t.Fatalf("secret leaked in ResultJSON: %s", string(cap.ResultJSON))
		}
		if len(cap.TelemetryJSON) != 1 {
			t.Fatalf("expected 1 telemetry batch, got %d", len(cap.TelemetryJSON))
		}
		if !strings.Contains(res.Details, `"prometheus_channels":3`) || !strings.Contains(res.Details, `"prometheus_endpoints":6`) {
			t.Fatalf("expected Prometheus gauges in Details: %s", res.Details)
		}
		eventID, teleStr := decodeTelemetryRecord(t, cap.TelemetryJSON[0])
		assertValidUUIDv7(t, eventID)
		for _, want := range []string{"asterisk.probe.up", "asterisk.ari.endpoints_total", "asterisk.ari.endpoints_online", "dev-pbx-01"} {
			if !strings.Contains(teleStr, want) {
				t.Fatalf("telemetry missing %s: %q", want, teleStr)
			}
		}
		if strings.Contains(teleStr, "asterisk.sip.rtt_ms") || strings.Contains(teleStr, "asterisk.prometheus.") {
			t.Fatalf("unexpected telemetry series for HTTP-only checks: %q", teleStr)
		}
	})

	t.Run("HTTP-only 403 stays CRITICAL without healthy SIP and emit_telemetry=false", func(t *testing.T) {
		runCase := func(checksJSON string, httpStatus int) sdk.Status {
			cap, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON: []byte(`{"host":"198.51.100.10","checks":` + checksJSON + `,"emit_telemetry":false}`),
				HTTPHandler: func(_ context.Context, _ sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
					return &sdk.HTTPResponse{Status: httpStatus}, nil
				},
			}, func() error { run_check(); return nil })
			if err != nil {
				t.Fatalf("RunLocalHost failed: %v", err)
			}
			if len(cap.TelemetryJSON) != 0 {
				t.Fatalf("expected no telemetry when emit_telemetry=false, got %d", len(cap.TelemetryJSON))
			}
			var res sdk.Result
			_ = json.Unmarshal(cap.ResultJSON, &res)
			return res.Status
		}
		if st := runCase(`["ari"]`, http.StatusForbidden); st != sdk.StatusCritical {
			t.Fatalf("sole ARI 403 expected CRITICAL, got %s", st)
		}
		if st := runCase(`["prometheus","ari"]`, http.StatusForbidden); st != sdk.StatusCritical {
			t.Fatalf("HTTP-only [prometheus,ari] 403 expected CRITICAL, got %s", st)
		}
		if st := runCase(`["prometheus","ari"]`, http.StatusUnauthorized); st != sdk.StatusCritical {
			t.Fatalf("HTTP-only [prometheus,ari] 401 expected CRITICAL, got %s", st)
		}
	})
}

func TestRunAsteriskCheckHTTPValidationAndDegradation(t *testing.T) {
	t.Run("ARI validates both info and endpoints responses before reporting OK", func(t *testing.T) {
		cases := []struct {
			name    string
			info    *sdk.HTTPResponse
			infoErr error
			ep      *sdk.HTTPResponse
			epErr   error
		}{
			{
				name: "info invalid JSON",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`not-json`)},
			},
			{
				name: "info missing system.version",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{}}`)},
			},
			{
				name:  "endpoints request error",
				info:  &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)},
				epErr: errors.New("timeout"),
			},
			{
				name: "endpoints 403",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)},
				ep:   &sdk.HTTPResponse{Status: http.StatusForbidden},
			},
			{
				name: "endpoints 401",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)},
				ep:   &sdk.HTTPResponse{Status: http.StatusUnauthorized},
			},
			{
				name: "endpoints invalid JSON",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)},
				ep:   &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"not":"array"}`)},
			},
			{
				name: "endpoints entry missing state",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)},
				ep:   &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`[{"resource":"1001"}]`)},
			},
			{
				name: "endpoints entry invalid state",
				info: &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)},
				ep:   &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`[{"state":"online"},{"state":"bogus"}]`)},
			},
		}
		noTele := false
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				deps := probeDeps{
					httpDo: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
						if strings.HasSuffix(req.URL, "/ari/asterisk/info") {
							return tc.info, tc.infoErr
						}
						return tc.ep, tc.epErr
					},
					now: time.Now,
				}
				res := runAsteriskCheck(Config{Host: "192.0.2.10", Checks: []string{"ari"}, EmitTelemetry: &noTele}, deps)
				if res.Status != sdk.StatusCritical {
					t.Fatalf("%s: status = %s, want CRITICAL (summary=%q)", tc.name, res.Status, res.Summary)
				}
				if strings.Contains(res.Details, "endpoints_online") || strings.Contains(res.Details, "endpoints_total") || strings.Contains(res.Details, "ari_version") {
					t.Fatalf("%s: failed ARI exposed partial fields in Details: %s", tc.name, res.Details)
				}
			})
		}

		for name, tc := range map[string]struct {
			body      string
			wantTotal float64
		}{
			"all offline preserves zero endpoints_online": {body: `[{"state":"offline"}]`, wantTotal: 1},
			"empty list preserves zero total and online":  {body: `[]`, wantTotal: 0},
		} {
			t.Run(name, func(t *testing.T) {
				deps := probeDeps{
					httpDo: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
						if strings.HasSuffix(req.URL, "/ari/asterisk/info") {
							return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"22.0"}}`)}, nil
						}
						return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(tc.body)}, nil
					},
					now: time.Now,
				}
				res := runAsteriskCheck(Config{Host: "192.0.2.10", Checks: []string{"ari"}, EmitTelemetry: &noTele}, deps)
				if res.Status != sdk.StatusOK {
					t.Fatalf("%s: status = %s, want OK", name, res.Status)
				}
				var details []map[string]any
				if err := json.Unmarshal([]byte(res.Details), &details); err != nil || len(details) != 1 {
					t.Fatalf("%s: invalid Details %q: %v", name, res.Details, err)
				}
				gotTotal, hasTotal := details[0]["endpoints_total"]
				gotOnline, hasOnline := details[0]["endpoints_online"]
				if !hasTotal || !hasOnline || gotTotal != tc.wantTotal || gotOnline != float64(0) {
					t.Fatalf("%s: Details = %s, want endpoints_total=%v endpoints_online=0", name, res.Details, tc.wantTotal)
				}
			})
		}
	})

	t.Run("Prometheus rejects HTML login page, malformed lines, duplicate labels, fractional timestamps, and empty bodies", func(t *testing.T) {
		noTele := false
		for name, body := range map[string]string{
			"HTML login page":      "<!DOCTYPE html>\n<html><body><form>Login</form></body></html>\n",
			"JSON error body":      `{"error":"unauthorized"}`,
			"comments only":        "# HELP up Up\n# TYPE up gauge\n",
			"empty body":           "",
			"bad label syntax":     "asterisk_channels_count{bad=\"unterminated} 2\n",
			"duplicate labels":     "asterisk_channels_count{tech=\"PJSIP\",tech=\"SIP\"} 4\n",
			"fractional timestamp": "asterisk_channels_count 4 1700000000.5\n",
			"non-numeric val":      "asterisk_channels_count not_a_number\n",
			"extra field":          "asterisk_channels_count 1 2 3\n",
		} {
			t.Run(name, func(t *testing.T) {
				deps := probeDeps{
					httpDo: func(_ sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
						return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(body)}, nil
					},
					now: time.Now,
				}
				res := runAsteriskCheck(Config{Host: "192.0.2.10", Checks: []string{"prometheus"}, EmitTelemetry: &noTele}, deps)
				if res.Status != sdk.StatusCritical {
					t.Fatalf("%s: status = %s, want CRITICAL (summary=%q)", name, res.Status, res.Summary)
				}
			})
		}
	})

	t.Run("HTTP 403/503 degrades to WARNING only with healthy SIP; 404/401 stay CRITICAL", func(t *testing.T) {
		noTele := false
		runWithSIP := func(sipOK bool, checks []string, httpStatus int) sdk.Status {
			deps := probeDeps{
				wsDial: func(_ sdk.WebSocketDialRequest, _ time.Duration) (sipTransport, error) {
					if !sipOK {
						return nil, errors.New("dial failed")
					}
					return &fakeSIPTransport{chunks: [][]byte{[]byte("SIP/2.0 200 OK\r\nContent-Length: 0\r\n\r\n")}}, nil
				},
				httpDo: func(_ sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
					return &sdk.HTTPResponse{Status: httpStatus}, nil
				},
				now: time.Now,
			}
			return runAsteriskCheck(Config{Host: "192.0.2.10", Checks: checks, EmitTelemetry: &noTele}, deps).Status
		}
		if st := runWithSIP(true, []string{"sip_wss", "ari"}, http.StatusForbidden); st != sdk.StatusWarning {
			t.Fatalf("healthy SIP + ARI 403 = %s, want WARNING", st)
		}
		if st := runWithSIP(true, []string{"ari", "sip_wss"}, http.StatusServiceUnavailable); st != sdk.StatusWarning {
			t.Fatalf("ARI 503 + healthy SIP = %s, want WARNING", st)
		}
		if st := runWithSIP(true, []string{"sip_wss", "ari"}, http.StatusNotFound); st != sdk.StatusCritical {
			t.Fatalf("healthy SIP + ARI 404 = %s, want CRITICAL", st)
		}
		if st := runWithSIP(true, []string{"sip_wss", "ari"}, http.StatusUnauthorized); st != sdk.StatusCritical {
			t.Fatalf("healthy SIP + ARI 401 = %s, want CRITICAL", st)
		}
		if st := runWithSIP(false, []string{"sip_wss", "ari"}, http.StatusForbidden); st != sdk.StatusCritical {
			t.Fatalf("failing SIP + ARI 403 = %s, want CRITICAL", st)
		}
	})

	t.Run("ARI before sip_wss attributes check label, SIP metadata, and SIP RTT to sip_wss", func(t *testing.T) {
		now := time.Unix(1700000000, 0).UTC()
		noTele := false
		deps := probeDeps{
			httpDo: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				now = now.Add(6 * time.Millisecond)
				if strings.HasSuffix(req.URL, "/ari/asterisk/info") {
					return &sdk.HTTPResponse{Status: http.StatusForbidden}, nil
				}
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`[]`)}, nil
			},
			wsDial: func(_ sdk.WebSocketDialRequest, _ time.Duration) (sipTransport, error) {
				now = now.Add(90 * time.Millisecond)
				return &fakeSIPTransport{chunks: [][]byte{[]byte("SIP/2.0 200 OK\r\nServer: Asterisk-SIP/22\r\nContent-Length: 0\r\n\r\n")}}, nil
			},
			now: func() time.Time { return now },
		}
		res := runAsteriskCheck(Config{Host: "192.0.2.10", Checks: []string{"ari", "sip_wss"}, EmitTelemetry: &noTele}, deps)
		if res.Status != sdk.StatusWarning {
			t.Fatalf("status = %s, want WARNING", res.Status)
		}
		if res.Labels["check"] != "sip_wss" || res.Labels["sip_status"] != "200" || res.Labels["server"] != "Asterisk-SIP/22" || res.Perfdata != "sip_rtt_ms=90.00;;;;" {
			t.Fatalf("inconsistent multi-check attribution: labels=%v perfdata=%q", res.Labels, res.Perfdata)
		}

		failFirstDeps := probeDeps{
			tcpDial: func(string, uint16, time.Duration) (sipTransport, error) {
				return nil, errors.New("connection refused")
			},
			wsDial: deps.wsDial,
			now:    deps.now,
		}
		res2 := runAsteriskCheck(Config{Host: "192.0.2.10", Checks: []string{"sip_tcp", "sip_wss"}, EmitTelemetry: &noTele}, failFirstDeps)
		if res2.Status != sdk.StatusCritical || res2.Labels["check"] != "sip_wss" || res2.Labels["sip_status"] != "200" || res2.Labels["server"] != "Asterisk-SIP/22" {
			t.Fatalf("failed-first SIP misattributed second transport metadata: status=%s labels=%v", res2.Status, res2.Labels)
		}
	})
}

type reflectingDigestTransport struct {
	chalHeader string
	respCode   int
	authSeen   string
	step       int
}

func (r *reflectingDigestTransport) Send(data []byte, _ time.Duration) error {
	for _, line := range strings.Split(string(data), "\r\n") {
		if strings.HasPrefix(line, "Authorization:") || strings.HasPrefix(line, "Proxy-Authorization:") {
			r.authSeen = line
		}
	}
	return nil
}

func (r *reflectingDigestTransport) Close() error { return nil }

func (r *reflectingDigestTransport) Recv(buf []byte, _ time.Duration) (int, error) {
	r.step++
	if r.step == 1 {
		msg := "SIP/2.0 " + http.StatusText(r.respCode)
		if r.respCode == http.StatusUnauthorized {
			msg = "SIP/2.0 401 Unauthorized\r\n" + r.chalHeader + "\r\nContent-Length: 0\r\n\r\n"
		} else {
			msg = "SIP/2.0 407 Proxy Authentication Required\r\n" + r.chalHeader + "\r\nContent-Length: 0\r\n\r\n"
		}
		return copy(buf, msg), nil
	}
	msg := "SIP/2.0 500 Reflected " + r.authSeen + "\r\nServer: Echo " + r.authSeen + "\r\nAllow: " + r.authSeen + "\r\nSupported: " + r.authSeen + "\r\nContent-Length: 0\r\n\r\n"
	return copy(buf, msg), nil
}

func intPtr(v int) *int { return &v }

func TestRunAsteriskCheckBudgetsThresholdsAndScrubbing(t *testing.T) {
	t.Run("clamps timeout_ms and escalates thresholds + scrubs secrets", func(t *testing.T) {
		now := time.Unix(1700000000, 0).UTC()
		var seenTimeout time.Duration
		pw := rand.Text()
		warn, crit, noTele := 10.0, 50.0, false
		deps := probeDeps{
			wsDial: func(_ sdk.WebSocketDialRequest, timeout time.Duration) (sipTransport, error) {
				seenTimeout = timeout
				now = now.Add(25 * time.Millisecond)
				return &fakeSIPTransport{
					chunks: [][]byte{[]byte("SIP/2.0 200 OK\r\nServer: Asterisk " + pw + "\r\nContent-Length: 0\r\n\r\n")},
				}, nil
			},
			now: func() time.Time { return now },
		}
		res := runAsteriskCheck(Config{
			Host:          "pbx01.example.com",
			Checks:        []string{"sip_wss"},
			Username:      "u",
			Password:      pw,
			TimeoutMS:     intPtr(50),
			WarnMS:        &warn,
			CritMS:        &crit,
			EmitTelemetry: &noTele,
		}, deps)
		if seenTimeout != 500*time.Millisecond {
			t.Fatalf("expected timeout clamped to 500ms, got %v", seenTimeout)
		}
		if res.Status != sdk.StatusWarning || res.Labels["sip_status"] != "200" {
			t.Fatalf("expected WARNING due to 25ms >= warn_ms=10, got status=%s labels=%v", res.Status, res.Labels)
		}
		if strings.Contains(res.Details, pw) || strings.Contains(res.Labels["server"], pw) || !strings.Contains(res.Labels["server"], "[REDACTED]") {
			t.Fatalf("secret not properly scrubbed: labels=%v details=%s", res.Labels, res.Details)
		}

		for name, tc := range map[string]struct {
			timeout *int
			want    time.Duration
		}{
			"omitted defaults to 8000ms": {timeout: nil, want: 8000 * time.Millisecond},
			"negative clamps to 500ms":   {timeout: intPtr(-1), want: 500 * time.Millisecond},
			"zero clamps to 500ms":       {timeout: intPtr(0), want: 500 * time.Millisecond},
			"large clamps to 8000ms":     {timeout: intPtr(20000), want: 8000 * time.Millisecond},
		} {
			t.Run(name, func(t *testing.T) {
				seenTimeout = 0
				runAsteriskCheck(Config{Host: "pbx01.example.com", Checks: []string{"sip_wss"}, TimeoutMS: tc.timeout, EmitTelemetry: &noTele}, deps)
				if seenTimeout != tc.want {
					t.Fatalf("%s: timeout = %v, want %v", name, seenTimeout, tc.want)
				}
			})
		}
	})

	t.Run("scrubs reflected Digest Authorization and Proxy-Authorization headers", func(t *testing.T) {
		noTele := false
		for name, tc := range map[string]struct {
			code int
			chal string
		}{
			"WWW-Authenticate":   {code: http.StatusUnauthorized, chal: `WWW-Authenticate: Digest realm="pbx.example.com", nonce="n1", qop="auth"`},
			"Proxy-Authenticate": {code: http.StatusProxyAuthRequired, chal: `Proxy-Authenticate: Digest realm="pbx.example.com", nonce="n2", qop="auth"`},
		} {
			t.Run(name, func(t *testing.T) {
				pw := rand.Text()
				tr := &reflectingDigestTransport{chalHeader: tc.chal, respCode: tc.code}
				deps := probeDeps{
					wsDial: func(_ sdk.WebSocketDialRequest, _ time.Duration) (sipTransport, error) { return tr, nil },
					now:    time.Now,
				}
				res := runAsteriskCheck(Config{
					Host:          "pbx01.example.com",
					Checks:        []string{"sip_wss"},
					Username:      "probeuser",
					Password:      pw,
					EmitTelemetry: &noTele,
				}, deps)
				if tr.authSeen == "" {
					t.Fatal("expected Digest retry header to be sent")
				}
				_, afterResp, ok := strings.Cut(tr.authSeen, `response="`)
				if !ok {
					t.Fatalf("missing response in %q", tr.authSeen)
				}
				respHash, _, _ := strings.Cut(afterResp, `"`)
				raw, _ := json.Marshal(res)
				for _, leak := range []string{pw, tr.authSeen, respHash} {
					if strings.Contains(string(raw), leak) {
						t.Fatalf("%s leaked %q in result: %s", name, leak, string(raw))
					}
				}
			})
		}
	})

	t.Run("expired budget short-circuits secondary ARI as CRITICAL", func(t *testing.T) {
		now := time.Unix(1700000000, 0).UTC()
		noTele := false
		deps := probeDeps{
			wsDial: func(_ sdk.WebSocketDialRequest, timeout time.Duration) (sipTransport, error) {
				now = now.Add(5 * time.Millisecond)
				return &fakeSIPTransport{
					chunks:  [][]byte{[]byte("SIP/2.0 200 OK\r\nContent-Length: 0\r\n\r\n")},
					onClose: func() { now = now.Add(timeout) },
				}, nil
			},
			httpDo: func(_ sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				t.Fatal("ARI HTTP call should not execute after timeout budget expires")
				return nil, nil
			},
			now: func() time.Time { return now },
		}
		res := runAsteriskCheck(Config{
			Host:          "pbx01.example.com",
			Checks:        []string{"sip_wss", "ari"},
			TimeoutMS:     intPtr(20000),
			EmitTelemetry: &noTele,
		}, deps)
		if res.Status != sdk.StatusCritical || !strings.Contains(res.Summary, "check timeout budget exhausted") {
			t.Fatalf("expected CRITICAL when secondary ARI skipped on budget exhaustion, got %+v", res)
		}
	})

	t.Run("sip_wss emits asterisk.sip.rtt_ms and asterisk.probe.up telemetry", func(t *testing.T) {
		now := time.Unix(1700000000, 0).UTC()
		deps := probeDeps{
			wsDial: func(_ sdk.WebSocketDialRequest, _ time.Duration) (sipTransport, error) {
				now = now.Add(12 * time.Millisecond)
				return &fakeSIPTransport{
					chunks: [][]byte{[]byte("SIP/2.0 200 OK\r\nServer: Asterisk/20\r\nContent-Length: 0\r\n\r\n")},
				}, nil
			},
			now: func() time.Time { return now },
		}
		cap, err := sdk.RunLocalHost(sdk.LocalHostOptions{}, func() error {
			return sdk.Execute(func() (*sdk.Result, error) {
				return runAsteriskCheck(Config{Host: "192.0.2.15", Checks: []string{"sip_wss"}, DeviceID: "dev-sip-1"}, deps), nil
			})
		})
		if err != nil {
			t.Fatalf("RunLocalHost failed: %v", err)
		}
		var res sdk.Result
		if err := json.Unmarshal(cap.ResultJSON, &res); err != nil {
			t.Fatalf("unmarshal result: %v", err)
		}
		if res.Status != sdk.StatusOK || res.Labels["sip_status"] != "200" {
			t.Fatalf("unexpected sip_wss result: %+v", res)
		}
		if len(cap.TelemetryJSON) != 1 {
			t.Fatalf("expected 1 telemetry batch, got %d", len(cap.TelemetryJSON))
		}
		eventID, teleStr := decodeTelemetryRecord(t, cap.TelemetryJSON[0])
		assertValidUUIDv7(t, eventID)
		ts := uint64(now.UTC().UnixNano())
		var tsBuf [8]byte
		binary.BigEndian.PutUint64(tsBuf[:], uint64(now.UTC().UnixMilli()))
		sum := sha256.Sum256([]byte(fmt.Sprintf("plugin:asterisk|192.0.2.15|dev-sip-1|sip_wss|%d", ts)))
		var wantUUID [16]byte
		copy(wantUUID[:6], tsBuf[2:8])
		copy(wantUUID[6:], sum[:10])
		wantUUID[6] = (wantUUID[6] & 0x0f) | 0x70
		wantUUID[8] = (wantUUID[8] & 0x3f) | 0x80
		wantEventID := fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", wantUUID[0:4], wantUUID[4:6], wantUUID[6:8], wantUUID[8:10], wantUUID[10:16])
		if eventID != wantEventID {
			t.Fatalf("telemetry event_id = %q, want deterministic RFC 9562 UUIDv7 %q", eventID, wantEventID)
		}
		for _, want := range []string{"asterisk.probe.up", "asterisk.sip.rtt_ms", "WSS", "200", "dev-sip-1"} {
			if !strings.Contains(teleStr, want) {
				t.Fatalf("telemetry missing %s: %q", want, teleStr)
			}
		}
	})

	t.Run("scrubs empty-username Basic token and JSON-escaped secret characters in Details", func(t *testing.T) {
		pw := rand.Text() + `"\`
		basicTok := base64.StdEncoding.EncodeToString([]byte(":" + pw))
		noTele := false
		deps := probeDeps{
			httpDo: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				if strings.HasSuffix(req.URL, "/ari/asterisk/info") {
					return &sdk.HTTPResponse{
						Status: http.StatusOK,
						Body:   []byte(`{"system":{"version":"22.0 ` + basicTok + ` ` + strings.ReplaceAll(strings.ReplaceAll(pw, `\`, `\\`), `"`, `\"`) + `"}}`),
					}, nil
				}
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`[]`)}, nil
			},
			now: time.Now,
		}
		res := runAsteriskCheck(Config{
			Host:          "pbx01.example.com",
			Checks:        []string{"ari"},
			ARIPassword:   pw,
			EmitTelemetry: &noTele,
		}, deps)
		escapedPassJSON, _ := json.Marshal(pw)
		escapedPass := string(escapedPassJSON[1 : len(escapedPassJSON)-1])
		if strings.Contains(res.Summary, basicTok) || strings.Contains(res.Details, basicTok) {
			t.Fatalf("empty-username Basic auth token %q leaked: summary=%q details=%q", basicTok, res.Summary, res.Details)
		}
		if strings.Contains(res.Details, escapedPass) || strings.Contains(res.Details, pw) {
			t.Fatalf("JSON-escaped secret %q leaked in Details: %s", escapedPass, res.Details)
		}
	})

	t.Run("preserves valid JSON Details when password matches numeric status code", func(t *testing.T) {
		noTele := false
		deps := probeDeps{
			wsDial: func(_ sdk.WebSocketDialRequest, _ time.Duration) (sipTransport, error) {
				return &fakeSIPTransport{
					chunks: [][]byte{[]byte("SIP/2.0 200 OK\r\nServer: Asterisk/22\r\nContent-Length: 0\r\n\r\n")},
				}, nil
			},
			now: time.Now,
		}
		res := runAsteriskCheck(Config{
			Host:          "pbx01.example.com",
			Checks:        []string{"sip_wss"},
			Username:      "probe",
			Password:      "200",
			EmitTelemetry: &noTele,
		}, deps)
		var decoded []map[string]any
		if err := json.Unmarshal([]byte(res.Details), &decoded); err != nil {
			t.Fatalf("Details is not valid JSON when password=200: %v (%s)", err, res.Details)
		}
		if len(decoded) != 1 || decoded[0]["sip_status"] != float64(200) {
			t.Fatalf("expected numeric sip_status=200 in Details, got %+v", decoded)
		}
	})

	t.Run("preserves leading and trailing spaces in ARI password, scrubs trimmed reflections, and never reuses SIP credentials for ARI", func(t *testing.T) {
		noTele := false
		wantUser, wantPass, trimmed := "ariuser", "  ari secret  ", "ari secret"
		wantTok := base64.StdEncoding.EncodeToString([]byte(wantUser + ":" + wantPass))
		wantHeader := "Basic " + wantTok
		var gotHeader string
		deps := probeDeps{
			httpDo: func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				gotHeader = req.Headers["Authorization"]
				if strings.HasSuffix(req.URL, "/ari/asterisk/info") {
					return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`{"system":{"version":"` + wantPass + `"}}`)}, nil
				}
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(`[]`)}, nil
			},
			now: time.Now,
		}
		res := runAsteriskCheck(Config{
			Host:          "pbx01.example.com",
			Checks:        []string{"ari"},
			ARIUsername:   wantUser,
			ARIPassword:   wantPass,
			EmitTelemetry: &noTele,
		}, deps)
		if gotHeader != wantHeader {
			t.Fatalf("Authorization = %q, want %q", gotHeader, wantHeader)
		}
		for _, leak := range []string{wantTok, wantPass, trimmed} {
			if strings.Contains(res.Summary, leak) || strings.Contains(res.Details, leak) {
				t.Fatalf("secret %q leaked: summary=%q details=%s", leak, res.Summary, res.Details)
			}
		}

		gotHeader = ""
		resNoFallback := runAsteriskCheck(Config{
			Host:          "pbx01.example.com",
			Checks:        []string{"ari"},
			ARIBaseURL:    "http://192.0.2.20:8088",
			Username:      "sipuser",
			Password:      "  sip secret  ",
			EmitTelemetry: &noTele,
		}, deps)
		if gotHeader != "" {
			t.Fatalf("ARI reused SIP credentials in Authorization header: %q", gotHeader)
		}
		if resNoFallback.Status != sdk.StatusOK {
			t.Fatalf("ARI without explicit credentials status = %s, want OK", resNoFallback.Status)
		}
	})
}
