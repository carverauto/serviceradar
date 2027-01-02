package main

import (
	"bufio"
	"context"
	"crypto/md5"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
	"github.com/gorilla/websocket"
	"google.golang.org/protobuf/proto"
)

const (
	asteriskStatusOK       = "OK"
	asteriskStatusCritical = "CRITICAL"
	asteriskStatusUnknown  = "UNKNOWN"
)

func dialLoopbackTCP(t *testing.T, hostAddr string, p uint16, timeout time.Duration) (net.Conn, int32) {
	t.Helper()
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	conn, err := (&net.Dialer{Timeout: timeout}).DialContext(context.Background(), "tcp", net.JoinHostPort(hostAddr, strconv.Itoa(int(p))))
	if err != nil {
		return nil, -5
	}
	return conn, 0
}

func TestAsteriskSIPWSSDigestAndTLSTrustUnderWasm(t *testing.T) {
	wasm := loadBuiltWasm(t, "asterisk.wasm")

	const (
		sipUser = "pbxprobe"
		devID   = "sr:pbx-wss-01"
	)

	pw := rand.Text()
	srv, port := startLoopbackSIPWSSServer(t, sipUser, pw)
	defer srv.Close()

	trustedRoots := x509.NewCertPool()
	trustedRoots.AddCert(srv.Certificate())

	cfgJSON := func(insecureSkipVerify bool) []byte {
		b, err := json.Marshal(map[string]any{
			"host":                 "127.0.0.1",
			"checks":               []string{"sip_wss"},
			"wss_port":             port,
			"wss_path":             "/ws",
			"username":             sipUser,
			"password":             pw,
			"insecure_skip_verify": insecureSkipVerify,
			"device_id":            devID,
		})
		if err != nil {
			t.Fatal(err)
		}
		return b
	}

	t.Run("trusted TLS and Digest auth succeeds with telemetry", func(t *testing.T) {
		host := &wasmHost{
			config:      cfgJSON(false),
			wsTLSConfig: &tls.Config{RootCAs: trustedRoots},
		}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusOK {
			t.Fatalf("status = %v, want OK; summary = %v", res["status"], res["summary"])
		}
		labels, _ := res["labels"].(map[string]any)
		if labels["sip_status"] != "200" {
			t.Fatalf("labels.sip_status = %v, want 200", labels["sip_status"])
		}
		if srvLabel, _ := labels["server"].(string); srvLabel == "" {
			t.Fatalf("labels.server is empty: %+v", labels)
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, pw)

		batch := decodeAsteriskTelemetryBatch(t, host)
		var upVal, rttVal float64
		var seenUp, seenRTT bool
		for _, m := range batch.GetMetrics() {
			switch m.GetName() {
			case "asterisk.probe.up":
				seenUp = true
				upVal = m.GetPoints()[0].GetValue()
			case "asterisk.sip.rtt_ms":
				seenRTT = true
				rttVal = m.GetPoints()[0].GetValue()
			}
		}
		if !seenUp || upVal != 1 {
			t.Fatalf("asterisk.probe.up = %v (seen=%v), want 1", upVal, seenUp)
		}
		if !seenRTT || rttVal <= 0 {
			t.Fatalf("asterisk.sip.rtt_ms = %v (seen=%v), want > 0", rttVal, seenRTT)
		}
		if batch.GetResource().GetDeviceId() != devID {
			t.Fatalf("resource.device_id = %q, want %q", batch.GetResource().GetDeviceId(), devID)
		}
	})

	t.Run("untrusted TLS fails cleanly with CRITICAL", func(t *testing.T) {
		host := &wasmHost{
			config:      cfgJSON(false),
			wsTLSConfig: &tls.Config{RootCAs: x509.NewCertPool()},
		}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusCritical {
			t.Fatalf("status = %v, want CRITICAL; summary = %v", res["status"], res["summary"])
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, pw)

		batch := decodeAsteriskTelemetryBatch(t, host)
		if val, ok := findAsteriskMetricValue(batch, "asterisk.probe.up"); !ok || val != 0 {
			t.Fatalf("asterisk.probe.up = %v (ok=%v), want 0", val, ok)
		}
	})

	t.Run("insecure_skip_verify overrides untrusted TLS", func(t *testing.T) {
		host := &wasmHost{
			config:      cfgJSON(true),
			wsTLSConfig: &tls.Config{RootCAs: x509.NewCertPool()},
		}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusOK {
			t.Fatalf("status = %v, want OK; summary = %v", res["status"], res["summary"])
		}
		labels, _ := res["labels"].(map[string]any)
		if labels["sip_status"] != "200" {
			t.Fatalf("labels.sip_status = %v, want 200", labels["sip_status"])
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, pw)
	})

	t.Run("large (>4 KiB) WSS SIP response and reflected Digest auth scrubbing", func(t *testing.T) {
		var reflectedAuth, reflectedResp string
		var mu sync.Mutex
		largeSrv, largePort := startLoopbackSIPWSSServerWithOpts(t, sipUser, pw, func(authHeader, digestResp string) string {
			mu.Lock()
			reflectedAuth, reflectedResp = authHeader, digestResp
			mu.Unlock()
			padding := strings.Repeat("x-pad-", 900)
			return "SIP/2.0 200 OK\r\n" +
				"Server: Asterisk-Lab-Sim/22.0 " + authHeader + "\r\n" +
				"Allow: OPTIONS, " + digestResp + "\r\n" +
				"Supported: timer, " + padding + "\r\n" +
				"Content-Length: 0\r\n\r\n"
		})
		defer largeSrv.Close()

		roots := x509.NewCertPool()
		roots.AddCert(largeSrv.Certificate())
		cfgBytes, err := json.Marshal(map[string]any{
			"host":     "127.0.0.1",
			"checks":   []string{"sip_wss"},
			"wss_port": largePort,
			"wss_path": "/ws",
			"username": sipUser,
			"password": pw,
		})
		if err != nil {
			t.Fatal(err)
		}
		host := &wasmHost{
			config:      cfgBytes,
			wsTLSConfig: &tls.Config{RootCAs: roots},
		}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusOK {
			t.Fatalf("status = %v, want OK; summary = %v", res["status"], res["summary"])
		}
		mu.Lock()
		authVal, respVal := reflectedAuth, reflectedResp
		mu.Unlock()
		if authVal == "" || respVal == "" {
			t.Fatal("expected Digest retry to be received by loopback WSS server")
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, pw, authVal, respVal)
	})

	t.Run("fresh WASI instances generate unique SIP transaction IDs and Digest cnonces", func(t *testing.T) {
		type capturedRun struct {
			callID, branch, fromTag, cnonce string
		}
		var mu sync.Mutex
		var runs []capturedRun
		uniqSrv, uniqPort := startLoopbackSIPWSSServerWithCapture(t, sipUser, pw, func(firstReq, retryReq string) {
			_, _, h1 := parseTestSIPRequest(firstReq)
			_, _, h2 := parseTestSIPRequest(retryReq)
			params, _ := parseTestDigestParams(h2["authorization"])
			var branch, tag string
			if _, after, ok := strings.Cut(h1["via"], "branch="); ok {
				branch, _, _ = strings.Cut(after, ";")
			}
			if _, after, ok := strings.Cut(h1["from"], "tag="); ok {
				tag, _, _ = strings.Cut(after, ";")
			}
			mu.Lock()
			runs = append(runs, capturedRun{
				callID:  h1["call-id"],
				branch:  strings.TrimSpace(branch),
				fromTag: strings.TrimSpace(tag),
				cnonce:  params["cnonce"],
			})
			mu.Unlock()
		})
		defer uniqSrv.Close()

		roots := x509.NewCertPool()
		roots.AddCert(uniqSrv.Certificate())
		cfgBytes, err := json.Marshal(map[string]any{
			"host":     "127.0.0.1",
			"checks":   []string{"sip_wss"},
			"wss_port": uniqPort,
			"wss_path": "/ws",
			"username": sipUser,
			"password": pw,
		})
		if err != nil {
			t.Fatal(err)
		}
		for range 2 {
			host := &wasmHost{config: cfgBytes, wsTLSConfig: &tls.Config{RootCAs: roots}}
			host.run(t, wasm, "run_check")
			if got := host.results[len(host.results)-1]["status"]; got != asteriskStatusOK {
				t.Fatalf("status = %v, want OK", got)
			}
		}
		mu.Lock()
		defer mu.Unlock()
		if len(runs) != 2 {
			t.Fatalf("captured %d runs, want 2", len(runs))
		}
		if runs[0].callID == runs[1].callID || runs[0].branch == runs[1].branch || runs[0].fromTag == runs[1].fromTag || runs[0].cnonce == runs[1].cnonce {
			t.Fatalf("fresh WASI instances reused SIP entropy: run0=%+v run1=%+v", runs[0], runs[1])
		}
	})
}

func TestAsteriskSIPTCPDigestAndRejectionUnderWasm(t *testing.T) {
	wasm := loadBuiltWasm(t, "asterisk.wasm")

	const sipUser = "tcpprobe"
	validPass, wrongPass := rand.Text(), rand.Text()

	port, stop := startLoopbackSIPTCPServer(t, sipUser, validPass)
	defer stop()

	t.Run("401 then Digest retry returns OK", func(t *testing.T) {
		cfgBytes, err := json.Marshal(map[string]any{
			"host":     "127.0.0.1",
			"checks":   []string{"sip_tcp"},
			"sip_port": port,
			"username": sipUser,
			"password": validPass,
		})
		if err != nil {
			t.Fatal(err)
		}
		host := &wasmHost{config: cfgBytes, tcpDial: dialLoopbackTCP}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusOK {
			t.Fatalf("status = %v, want OK; summary = %v", res["status"], res["summary"])
		}
		labels, _ := res["labels"].(map[string]any)
		if labels["sip_status"] != "200" {
			t.Fatalf("labels.sip_status = %v, want 200", labels["sip_status"])
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, validPass)

		batch := decodeAsteriskTelemetryBatch(t, host)
		if val, ok := findAsteriskMetricValue(batch, "asterisk.probe.up"); !ok || val != 1 {
			t.Fatalf("asterisk.probe.up = %v (ok=%v), want 1", val, ok)
		}
		if rtt, ok := findAsteriskMetricValue(batch, "asterisk.sip.rtt_ms"); !ok || rtt <= 0 {
			t.Fatalf("asterisk.sip.rtt_ms = %v (ok=%v), want > 0", rtt, ok)
		}
	})

	t.Run("401 after Digest retry returns CRITICAL without leaking password", func(t *testing.T) {
		cfgBytes, err := json.Marshal(map[string]any{
			"host":     "127.0.0.1",
			"checks":   []string{"sip_tcp"},
			"sip_port": port,
			"username": sipUser,
			"password": wrongPass,
		})
		if err != nil {
			t.Fatal(err)
		}
		host := &wasmHost{config: cfgBytes, tcpDial: dialLoopbackTCP}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusCritical {
			t.Fatalf("status = %v, want CRITICAL; summary = %v", res["status"], res["summary"])
		}
		labels, _ := res["labels"].(map[string]any)
		if labels["sip_status"] != "401" {
			t.Fatalf("labels.sip_status = %v, want 401", labels["sip_status"])
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, validPass, wrongPass)

		batch := decodeAsteriskTelemetryBatch(t, host)
		if val, ok := findAsteriskMetricValue(batch, "asterisk.probe.up"); !ok || val != 0 {
			t.Fatalf("asterisk.probe.up = %v (ok=%v), want 0", val, ok)
		}
	})
}

func TestAsteriskARIAndPrometheusPluginInputsEnvelopeUnderWasm(t *testing.T) {
	wasm := loadBuiltWasm(t, "asterisk.wasm")

	const ariUser = "ariprobe"
	pw := rand.Text()
	wantBasic := "Basic " + base64.StdEncoding.EncodeToString([]byte(ariUser+":"+pw))

	t.Run("unwraps serviceradar.plugin_inputs.v1 and emits ARI endpoint metrics", func(t *testing.T) {
		cfgBytes, err := json.Marshal(map[string]any{
			"schema": "serviceradar.plugin_inputs.v1",
			"template": map[string]any{
				"host":           "pbx01.example.com",
				"checks":         []string{"ari", "prometheus"},
				"ari_base_url":   "https://pbx01.example.com:8089",
				"prometheus_url": "https://pbx01.example.com:8089/metrics",
				"ari_username":   ariUser,
				"ari_password":   pw,
				"device_id":      "sr:pbx-ari-01",
			},
		})
		if err != nil {
			t.Fatal(err)
		}

		host := &wasmHost{
			config: cfgBytes,
			httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
				t.Helper()
				switch req.URL {
				case "https://pbx01.example.com:8089/ari/asterisk/info":
					if req.Headers["Authorization"] != wantBasic {
						t.Fatalf("ARI Authorization = %q, want Basic auth", req.Headers["Authorization"])
					}
					return wasmHTTPEnvelopeResponse{
						Status: http.StatusOK,
						Body:   []byte(`{"system":{"version":"22.12.0"}}`),
					}
				case "https://pbx01.example.com:8089/ari/endpoints":
					return wasmHTTPEnvelopeResponse{
						Status: http.StatusOK,
						Body:   []byte(`[{"state":"online"},{"state":"online"},{"state":"offline"}]`),
					}
				case "https://pbx01.example.com:8089/metrics":
					return wasmHTTPEnvelopeResponse{
						Status: http.StatusOK,
						Body:   []byte("# TYPE asterisk_channels_count gauge\nasterisk_channels_count 2\nasterisk_endpoints_count 3\n"),
					}
				default:
					t.Fatalf("unexpected HTTP URL: %s", req.URL)
					return wasmHTTPEnvelopeResponse{Status: http.StatusNotFound}
				}
			},
		}
		host.run(t, wasm, "run_check")

		if host.httpCalls != 3 {
			t.Fatalf("httpCalls = %d, want 3", host.httpCalls)
		}
		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusOK {
			t.Fatalf("status = %v, want OK; summary = %v", res["status"], res["summary"])
		}
		if summary, _ := res["summary"].(string); !strings.Contains(summary, "22.12.0") || !strings.Contains(summary, "channels=2") || !strings.Contains(summary, "endpoints=3") {
			t.Fatalf("summary = %q, want ARI version 22.12.0 and Prometheus gauges", summary)
		}
		if details, _ := res["details"].(string); !strings.Contains(details, `"prometheus_channels":2`) || !strings.Contains(details, `"prometheus_endpoints":3`) {
			t.Fatalf("details = %q, want extracted Prometheus gauges", details)
		}
		if perfdata, _ := res["perfdata"].(string); strings.Contains(perfdata, "sip_rtt_ms") {
			t.Fatalf("perfdata = %q, must not emit sip_rtt_ms for HTTP-only probes", perfdata)
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, pw, strings.TrimPrefix(wantBasic, "Basic "))

		batch := decodeAsteriskTelemetryBatch(t, host)
		if total, ok := findAsteriskMetricValue(batch, "asterisk.ari.endpoints_total"); !ok || total != 3 {
			t.Fatalf("asterisk.ari.endpoints_total = %v (ok=%v), want 3", total, ok)
		}
		if online, ok := findAsteriskMetricValue(batch, "asterisk.ari.endpoints_online"); !ok || online != 2 {
			t.Fatalf("asterisk.ari.endpoints_online = %v (ok=%v), want 2", online, ok)
		}
		if _, ok := findAsteriskMetricValue(batch, "asterisk.prometheus.channels_count"); ok {
			t.Fatal("unexpected asterisk.prometheus.channels_count telemetry metric")
		}
		if _, ok := findAsteriskMetricValue(batch, "asterisk.prometheus.endpoints_count"); ok {
			t.Fatal("unexpected asterisk.prometheus.endpoints_count telemetry metric")
		}
	})

	t.Run("ARI 403 returns CRITICAL cleanly", func(t *testing.T) {
		cfgBytes, err := json.Marshal(map[string]any{
			"host":         "pbx01.example.com",
			"checks":       []string{"ari"},
			"ari_base_url": "https://pbx01.example.com:8089",
			"ari_username": ariUser,
			"ari_password": pw,
		})
		if err != nil {
			t.Fatal(err)
		}

		host := &wasmHost{
			config: cfgBytes,
			httpEnvelope: func(_ *testing.T, _ wasmHTTPRequest) wasmHTTPEnvelopeResponse {
				return wasmHTTPEnvelopeResponse{Status: http.StatusForbidden}
			},
		}
		host.run(t, wasm, "run_check")

		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusCritical {
			t.Fatalf("status = %v, want CRITICAL; summary = %v", res["status"], res["summary"])
		}
		assertNoAsteriskSecretLeak(t, res, host.telemetry, pw, strings.TrimPrefix(wantBasic, "Basic "))

		batch := decodeAsteriskTelemetryBatch(t, host)
		if up, ok := findAsteriskMetricValue(batch, "asterisk.probe.up"); !ok || up != 0 {
			t.Fatalf("asterisk.probe.up = %v (ok=%v), want 0", up, ok)
		}
	})
}

func TestAsteriskBudgetExhaustionAndInvalidConfigUnderWasm(t *testing.T) {
	wasm := loadBuiltWasm(t, "asterisk.wasm")

	t.Run("stalled backend respects timeout_ms=500 bounded budget", func(t *testing.T) {
		ln, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		var wg sync.WaitGroup
		defer func() {
			close(done)
			_ = ln.Close()
			wg.Wait()
		}()
		go func() {
			for {
				c, aErr := ln.Accept()
				if aErr != nil {
					return
				}
				wg.Add(1)
				go func(conn net.Conn) {
					defer wg.Done()
					defer func() { _ = conn.Close() }()
					<-done
				}(c)
			}
		}()

		port := ln.Addr().(*net.TCPAddr).Port
		cfgBytes, err := json.Marshal(map[string]any{
			"host":       "127.0.0.1",
			"checks":     []string{"sip_tcp"},
			"sip_port":   port,
			"timeout_ms": 500,
		})
		if err != nil {
			t.Fatal(err)
		}

		host := &wasmHost{
			config: cfgBytes,
			tcpDial: func(t *testing.T, hostAddr string, p uint16, timeout time.Duration) (net.Conn, int32) {
				t.Helper()
				if timeout <= 0 || timeout > 500*time.Millisecond {
					t.Fatalf("expected bounded step timeout <= 500ms, got %v", timeout)
				}
				time.Sleep(200 * time.Millisecond)
				return dialLoopbackTCP(t, hostAddr, p, timeout)
			},
		}

		host.run(t, wasm, "run_check")

		if host.lastRunDuration >= 2*time.Second {
			t.Fatalf("stalled probe took %v, expected bounded completion < 2s", host.lastRunDuration)
		}
		if len(host.tcpWriteTimeouts) == 0 || len(host.tcpReadTimeouts) == 0 {
			t.Fatalf("expected tcp_write and tcp_read to execute, got writes=%v reads=%v", host.tcpWriteTimeouts, host.tcpReadTimeouts)
		}
		for _, d := range host.tcpWriteTimeouts {
			if d <= 0 || d > 350*time.Millisecond {
				t.Fatalf("tcp_write timeout = %v, want (0, 350ms]", d)
			}
		}
		for _, d := range host.tcpReadTimeouts {
			if d <= 0 || d > 350*time.Millisecond {
				t.Fatalf("tcp_read timeout = %v, want (0, 350ms]", d)
			}
		}
		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusCritical {
			t.Fatalf("status = %v, want CRITICAL; summary = %v", res["status"], res["summary"])
		}
	})

	t.Run("early EOF on partial SIP response returns CRITICAL promptly", func(t *testing.T) {
		ln, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		var wg sync.WaitGroup
		defer func() {
			_ = ln.Close()
			wg.Wait()
		}()
		go func() {
			for {
				c, aErr := ln.Accept()
				if aErr != nil {
					return
				}
				wg.Add(1)
				go func(conn net.Conn) {
					defer wg.Done()
					defer func() { _ = conn.Close() }()
					reader := bufio.NewReader(conn)
					for {
						line, rErr := reader.ReadString('\n')
						if rErr != nil || line == "\r\n" || line == "\n" {
							break
						}
					}
					_, _ = conn.Write([]byte("SIP/2.0 200 OK\r\nServer: Half\r\n"))
				}(c)
			}
		}()

		port := ln.Addr().(*net.TCPAddr).Port
		cfgBytes, err := json.Marshal(map[string]any{
			"host":       "127.0.0.1",
			"checks":     []string{"sip_tcp"},
			"sip_port":   port,
			"timeout_ms": 4000,
		})
		if err != nil {
			t.Fatal(err)
		}

		host := &wasmHost{config: cfgBytes, tcpDial: dialLoopbackTCP}
		host.run(t, wasm, "run_check")

		if host.lastRunDuration >= time.Second {
			t.Fatalf("early EOF probe took %v, expected prompt completion < 1s", host.lastRunDuration)
		}
		res := host.results[len(host.results)-1]
		if res["status"] != asteriskStatusCritical {
			t.Fatalf("status = %v, want CRITICAL; summary = %v", res["status"], res["summary"])
		}
	})

	t.Run("invalid configurations return UNKNOWN with zero telemetry", func(t *testing.T) {
		for _, tc := range []struct {
			name string
			raw  string
		}{
			{name: "malformed JSON", raw: `{bad`},
			{name: "missing host", raw: `{}`},
			{name: "unsupported sip_tls check", raw: `{"host":"pbx01.example.com","checks":["sip_tls"]}`},
		} {
			t.Run(tc.name, func(t *testing.T) {
				host := &wasmHost{config: []byte(tc.raw)}
				host.run(t, wasm, "run_check")
				res := host.results[len(host.results)-1]
				if res["status"] != asteriskStatusUnknown {
					t.Fatalf("status = %v, want UNKNOWN; summary = %v", res["status"], res["summary"])
				}
				if len(host.telemetry) != 0 {
					t.Fatalf("telemetry emissions = %d, want 0", len(host.telemetry))
				}
			})
		}
	})
}

func startLoopbackSIPWSSServer(t *testing.T, expectedUser, expectedPass string) (*httptest.Server, int) {
	t.Helper()
	return startLoopbackSIPWSSServerFull(t, expectedUser, expectedPass, nil, nil)
}

func startLoopbackSIPWSSServerWithOpts(t *testing.T, expectedUser, expectedPass string, onOK func(authHeader, digestResp string) string) (*httptest.Server, int) {
	t.Helper()
	return startLoopbackSIPWSSServerFull(t, expectedUser, expectedPass, onOK, nil)
}

func startLoopbackSIPWSSServerWithCapture(t *testing.T, expectedUser, expectedPass string, onRetry func(firstReq, retryReq string)) (*httptest.Server, int) {
	t.Helper()
	return startLoopbackSIPWSSServerFull(t, expectedUser, expectedPass, nil, onRetry)
}

func startLoopbackSIPWSSServerFull(t *testing.T, expectedUser, expectedPass string, onOK func(authHeader, digestResp string) string, onRetry func(firstReq, retryReq string)) (*httptest.Server, int) {
	t.Helper()
	const (
		realm  = "asterisk.example.com"
		nonce  = "wss-nonce-01"
		opaque = "wss-op-01"
	)
	upgrader := websocket.Upgrader{
		Subprotocols: []string{"sip"},
		CheckOrigin:  func(*http.Request) bool { return true },
	}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/ws" {
			http.NotFound(w, r)
			return
		}
		if !strings.Contains(strings.ToLower(r.Header.Get("Sec-WebSocket-Protocol")), "sip") {
			http.Error(w, "missing sip subprotocol", http.StatusBadRequest)
			return
		}
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()

		_, portStr, _ := net.SplitHostPort(r.Host)
		expectedURI := "sip:" + net.JoinHostPort("127.0.0.1", portStr)
		var firstCallID, firstReq string
		for {
			_, data, rErr := conn.ReadMessage()
			if rErr != nil {
				return
			}
			req := string(data)
			if !strings.Contains(req, "From: <sip:"+expectedUser+"@") || strings.Contains(req, "From: <sip:serviceradar@") {
				_ = conn.WriteMessage(websocket.BinaryMessage, []byte("SIP/2.0 400 Bad From Header\r\nContent-Length: 0\r\n\r\n"))
				return
			}
			if !strings.Contains(req, "Authorization:") {
				method, reqURI, headers := parseTestSIPRequest(req)
				if method != "OPTIONS" || reqURI != expectedURI || headers["cseq"] != "1 OPTIONS" {
					_ = conn.WriteMessage(websocket.BinaryMessage, []byte("SIP/2.0 400 Bad Request\r\nContent-Length: 0\r\n\r\n"))
					return
				}
				firstCallID, firstReq = headers["call-id"], req
				chal := fmt.Sprintf("SIP/2.0 401 Unauthorized\r\nServer: Asterisk-Lab-Sim/22.0\r\nWWW-Authenticate: Digest realm=%q, nonce=%q, opaque=%q, algorithm=MD5, qop=\"auth\"\r\nContent-Length: 0\r\n\r\n", realm, nonce, opaque)
				_ = conn.WriteMessage(websocket.BinaryMessage, []byte(chal))
				continue
			}
			authHdr, digestResp, ok := verifySIPDigestAuth(req, firstCallID, expectedUser, expectedPass, realm, nonce, opaque, expectedURI)
			if ok {
				if onRetry != nil {
					onRetry(firstReq, req)
				}
				body := "SIP/2.0 200 OK\r\nServer: Asterisk-Lab-Sim/22.0\r\nAllow: INVITE, ACK, CANCEL, OPTIONS, BYE\r\nSupported: replaces, timer, path\r\nContent-Length: 0\r\n\r\n"
				if onOK != nil {
					body = onOK(authHdr, digestResp)
				}
				_ = conn.WriteMessage(websocket.BinaryMessage, []byte(body))
			} else {
				_ = conn.WriteMessage(websocket.BinaryMessage, []byte("SIP/2.0 401 Unauthorized\r\nServer: Asterisk-Lab-Sim/22.0\r\nContent-Length: 0\r\n\r\n"))
			}
		}
	}))
	parsed, err := url.Parse(srv.URL)
	if err != nil {
		srv.Close()
		t.Fatal(err)
	}
	port, err := strconv.Atoi(parsed.Port())
	if err != nil {
		srv.Close()
		t.Fatal(err)
	}
	return srv, port
}

func startLoopbackSIPTCPServer(t *testing.T, expectedUser, expectedPass string) (int, func()) {
	t.Helper()
	const (
		realm = "tcp.example.com"
		nonce = "tcp-nonce-01"
	)
	ln, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	expectedURI := "sip:" + net.JoinHostPort("127.0.0.1", strconv.Itoa(port))

	go func() {
		for {
			c, aErr := ln.Accept()
			if aErr != nil {
				return
			}
			go func(conn net.Conn) {
				defer func() { _ = conn.Close() }()
				reader := bufio.NewReader(conn)
				var firstCallID string
				for {
					var b strings.Builder
					for {
						line, rErr := reader.ReadString('\n')
						if rErr != nil {
							return
						}
						b.WriteString(line)
						if line == "\r\n" || line == "\n" {
							break
						}
					}
					req := b.String()
					if !strings.Contains(req, "Authorization:") {
						method, reqURI, headers := parseTestSIPRequest(req)
						if method != "OPTIONS" || reqURI != expectedURI || headers["cseq"] != "1 OPTIONS" {
							_, _ = conn.Write([]byte("SIP/2.0 400 Bad Request\r\nContent-Length: 0\r\n\r\n"))
							return
						}
						firstCallID = headers["call-id"]
						chal := fmt.Sprintf("SIP/2.0 401 Unauthorized\r\nServer: Asterisk-TCP-Sim/22.0\r\nWWW-Authenticate: Digest realm=%q, nonce=%q, algorithm=MD5, qop=\"auth\"\r\nContent-Length: 0\r\n\r\n", realm, nonce)
						_, _ = conn.Write([]byte(chal))
						continue
					}
					if _, _, ok := verifySIPDigestAuth(req, firstCallID, expectedUser, expectedPass, realm, nonce, "", expectedURI); ok {
						_, _ = conn.Write([]byte("SIP/2.0 200 OK\r\nServer: Asterisk-TCP-Sim/22.0\r\nAllow: OPTIONS, INVITE\r\nSupported: timer\r\nContent-Length: 0\r\n\r\n"))
					} else {
						_, _ = conn.Write([]byte("SIP/2.0 401 Unauthorized\r\nServer: Asterisk-TCP-Sim/22.0\r\nContent-Length: 0\r\n\r\n"))
					}
				}
			}(c)
		}
	}()
	return port, func() { _ = ln.Close() }
}

func parseTestSIPRequest(req string) (string, string, map[string]string) {
	lines := strings.Split(strings.ReplaceAll(req, "\r\n", "\n"), "\n")
	if len(lines) == 0 {
		return "", "", nil
	}
	parts := strings.Fields(lines[0])
	if len(parts) < 3 || parts[2] != "SIP/2.0" {
		return "", "", nil
	}
	hdrs := make(map[string]string, len(lines))
	for _, line := range lines[1:] {
		if k, v, ok := strings.Cut(line, ":"); ok {
			hdrs[strings.ToLower(strings.TrimSpace(k))] = strings.TrimSpace(v)
		}
	}
	return parts[0], parts[1], hdrs
}

func parseTestDigestParams(auth string) (map[string]string, bool) {
	s := strings.TrimSpace(auth)
	if len(s) < 7 || !strings.EqualFold(s[:7], "Digest ") {
		return nil, false
	}
	rest := strings.TrimSpace(s[7:])
	params := make(map[string]string, 10)
	for rest != "" {
		k, v, ok := strings.Cut(rest, "=")
		if !ok {
			return nil, false
		}
		key := strings.ToLower(strings.TrimSpace(k))
		v = strings.TrimSpace(v)
		var val string
		if strings.HasPrefix(v, `"`) {
			var b strings.Builder
			i := 1
			for ; i < len(v) && v[i] != '"'; i++ {
				if v[i] == '\\' {
					if i++; i >= len(v) {
						return nil, false
					}
				}
				b.WriteByte(v[i])
			}
			if i >= len(v) {
				return nil, false
			}
			val = b.String()
			rest = strings.TrimSpace(v[i+1:])
			rest = strings.TrimSpace(strings.TrimPrefix(rest, ","))
		} else {
			val, rest, _ = strings.Cut(v, ",")
			val = strings.TrimSpace(val)
			rest = strings.TrimSpace(rest)
		}
		params[key] = val
	}
	return params, true
}

func verifySIPDigestAuth(req, expectedCallID, user, pass, realm, nonce, opaque, uri string) (string, string, bool) {
	method, reqURI, headers := parseTestSIPRequest(req)
	if method != "OPTIONS" || reqURI != uri || headers["cseq"] != "2 OPTIONS" {
		return "", "", false
	}
	if expectedCallID != "" && headers["call-id"] != expectedCallID {
		return "", "", false
	}
	authHdr := headers["authorization"]
	params, ok := parseTestDigestParams(authHdr)
	if !ok {
		return "", "", false
	}
	if params["username"] != user ||
		params["realm"] != realm ||
		params["nonce"] != nonce ||
		params["uri"] != uri ||
		params["qop"] != "auth" ||
		params["nc"] != "00000001" ||
		params["cnonce"] == "" {
		return "", "", false
	}
	if algo := params["algorithm"]; algo != "" && !strings.EqualFold(algo, "MD5") {
		return "", "", false
	}
	if opaque != "" && params["opaque"] != opaque {
		return "", "", false
	}
	md5Hex := func(s string) string {
		sum := md5.Sum([]byte(s))
		return hex.EncodeToString(sum[:])
	}
	ha1 := md5Hex(params["username"] + ":" + params["realm"] + ":" + pass)
	ha2 := md5Hex(method + ":" + params["uri"])
	wantResp := md5Hex(ha1 + ":" + params["nonce"] + ":" + params["nc"] + ":" + params["cnonce"] + ":" + params["qop"] + ":" + ha2)
	return authHdr, params["response"], params["response"] == wantResp
}

func decodeAsteriskTelemetryBatch(t *testing.T, host *wasmHost) *metricpb.MetricBatch {
	t.Helper()
	if len(host.telemetry) != 1 {
		t.Fatalf("telemetry emissions = %d, want 1", len(host.telemetry))
	}
	var teleBatch struct {
		Records []struct {
			PayloadKind string `json:"payload_kind"`
			Payload     string `json:"payload"`
		} `json:"records"`
	}
	if err := json.Unmarshal(host.telemetry[0], &teleBatch); err != nil {
		t.Fatalf("unmarshal telemetry batch: %v", err)
	}
	if len(teleBatch.Records) != 1 {
		t.Fatalf("telemetry records = %d, want 1", len(teleBatch.Records))
	}
	rawProto, err := base64.StdEncoding.DecodeString(teleBatch.Records[0].Payload)
	if err != nil {
		t.Fatalf("decode telemetry payload: %v", err)
	}
	var batch metricpb.MetricBatch
	if err := proto.Unmarshal(rawProto, &batch); err != nil {
		t.Fatalf("unmarshal MetricBatch: %v", err)
	}
	if batch.GetSchemaVersion() != "serviceradar.metric.v1" {
		t.Fatalf("schema_version = %q, want serviceradar.metric.v1", batch.GetSchemaVersion())
	}
	return &batch
}

func findAsteriskMetricValue(batch *metricpb.MetricBatch, name string) (float64, bool) {
	for _, m := range batch.GetMetrics() {
		if m.GetName() == name && len(m.GetPoints()) > 0 {
			return m.GetPoints()[0].GetValue(), true
		}
	}
	return 0, false
}

func assertNoAsteriskSecretLeak(t *testing.T, res map[string]any, telemetry [][]byte, secrets ...string) {
	t.Helper()
	rawRes, err := json.Marshal(res)
	if err != nil {
		t.Fatal(err)
	}
	for _, sec := range secrets {
		if sec == "" {
			continue
		}
		if strings.Contains(string(rawRes), sec) {
			t.Fatalf("result leaked secret %q: %s", sec, rawRes)
		}
		for _, tele := range telemetry {
			if strings.Contains(string(tele), sec) {
				t.Fatalf("telemetry JSON leaked secret %q", sec)
			}
			var teleBatch struct {
				Records []struct {
					Payload string `json:"payload"`
				} `json:"records"`
			}
			if json.Unmarshal(tele, &teleBatch) == nil {
				for _, rec := range teleBatch.Records {
					if raw, dErr := base64.StdEncoding.DecodeString(rec.Payload); dErr == nil {
						if strings.Contains(string(raw), sec) {
							t.Fatalf("telemetry protobuf payload leaked secret %q", sec)
						}
					}
				}
			}
		}
	}
}
