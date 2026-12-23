package onvifreplayer

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func soapPost(t *testing.T, url, body string) *http.Response {
	t.Helper()
	resp, err := http.Post(url, "application/soap+xml; charset=utf-8", strings.NewReader(body))
	if err != nil {
		t.Fatalf("POST %s: %v", url, err)
	}
	return resp
}

func wsseEnvelope(user, pass, actionBody string) string {
	nonce := []byte("0123456789abcdef")
	created := "2026-12-22T21:00:00Z"
	digest := ComputePasswordDigest(nonce, created, pass)
	nonceB64 := base64.StdEncoding.EncodeToString(nonce)
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope"
              xmlns:wsse="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd"
              xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">
  <env:Header>
    <wsse:Security>
      <wsse:UsernameToken>
        <wsse:Username>%s</wsse:Username>
        <wsse:Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">%s</wsse:Password>
        <wsse:Nonce>%s</wsse:Nonce>
        <wsu:Created>%s</wsu:Created>
      </wsse:UsernameToken>
    </wsse:Security>
  </env:Header>
  <env:Body>%s</env:Body>
</env:Envelope>`, user, digest, nonceB64, created, actionBody)
}

func TestONVIFSOAPOperationsAndWSSEAuth(t *testing.T) {
	cfg := Config{
		RTSPPort:        8554,
		PublicRTSPPort:  8554,
		Manufacturer:    "ServiceRadar",
		Model:           "Demo-ONVIF-POS-1080",
		FirmwareVersion: "1.0.0-demo",
		SerialNumber:    "SR-ONVIF-CHECKOUT-01",
		HardwareID:      "sr-onvif-v1",
		MACAddress:      "02:53:52:00:01:01",
		Username:        "admin",
		Password:        "demo-pass",
		Profiles:        DefaultProfiles(),
	}

	ts := httptest.NewServer(NewHandler(cfg))
	defer ts.Close()

	// GetSystemDateAndTime works without auth per ONVIF Core Spec.
	resp := soapPost(t, ts.URL+"/onvif/device_service", `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope"><env:Body><tds:GetSystemDateAndTime xmlns:tds="http://www.onvif.org/ver10/device/wsdl"/></env:Body></env:Envelope>`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GetSystemDateAndTime status = %d, want 200", resp.StatusCode)
	}
	_ = resp.Body.Close()

	// Unauthenticated GetDeviceInformation must be rejected.
	resp = soapPost(t, ts.URL+"/onvif/device_service", `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope"><env:Body><tds:GetDeviceInformation xmlns:tds="http://www.onvif.org/ver10/device/wsdl"/></env:Body></env:Envelope>`)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauthenticated GetDeviceInformation status = %d, want 401", resp.StatusCode)
	}
	_ = resp.Body.Close()

	// Wrong WS-UsernameToken password must be rejected.
	resp = soapPost(t, ts.URL+"/onvif/device_service", wsseEnvelope("admin", "wrong", `<tds:GetDeviceInformation xmlns:tds="http://www.onvif.org/ver10/device/wsdl"/>`))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("wrong password status = %d, want 401", resp.StatusCode)
	}
	_ = resp.Body.Close()

	// Valid WS-UsernameToken PasswordDigest succeeds across device + media calls.
	resp = soapPost(t, ts.URL+"/onvif/device_service", wsseEnvelope("admin", "demo-pass", `<tds:GetDeviceInformation xmlns:tds="http://www.onvif.org/ver10/device/wsdl"/>`))
	var buf bytes.Buffer
	_, _ = buf.ReadFrom(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(buf.String(), "SR-ONVIF-CHECKOUT-01") {
		t.Fatalf("GetDeviceInformation failed: status=%d body=%s", resp.StatusCode, buf.String())
	}

	// GetProfiles returns both default profiles.
	resp = soapPost(t, ts.URL+"/onvif/media_service", wsseEnvelope("admin", "demo-pass", `<trt:GetProfiles xmlns:trt="http://www.onvif.org/ver10/media/wsdl"/>`))
	buf.Reset()
	_, _ = buf.ReadFrom(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(buf.String(), `token="profile_main"`) || !strings.Contains(buf.String(), `token="profile_sub"`) {
		t.Fatalf("GetProfiles failed: status=%d body=%s", resp.StatusCode, buf.String())
	}

	// GetStreamUri returns the profile's RTSP URL.
	resp = soapPost(t, ts.URL+"/onvif/media_service", wsseEnvelope("admin", "demo-pass", `<trt:GetStreamUri xmlns:trt="http://www.onvif.org/ver10/media/wsdl"><trt:ProfileToken>profile_main</trt:ProfileToken></trt:GetStreamUri>`))
	buf.Reset()
	_, _ = buf.ReadFrom(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(buf.String(), ":8554/checkout-main") {
		t.Fatalf("GetStreamUri failed: status=%d body=%s", resp.StatusCode, buf.String())
	}

	// Unknown ProfileToken returns a 400 SOAP Fault.
	resp = soapPost(t, ts.URL+"/onvif/media_service", wsseEnvelope("admin", "demo-pass", `<trt:GetStreamUri xmlns:trt="http://www.onvif.org/ver10/media/wsdl"><trt:ProfileToken>nope</trt:ProfileToken></trt:GetStreamUri>`))
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("unknown ProfileToken status = %d, want 400", resp.StatusCode)
	}

	// Snapshot endpoint serves a valid JPEG with HTTP Basic auth.
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/snapshot/profile_main.jpg", nil)
	req.SetBasicAuth("admin", "demo-pass")
	snapResp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("GET snapshot: %v", err)
	}
	defer func() { _ = snapResp.Body.Close() }()
	if snapResp.StatusCode != http.StatusOK {
		t.Fatalf("snapshot status = %d, want 200", snapResp.StatusCode)
	}
	if _, err := jpeg.Decode(snapResp.Body); err != nil {
		t.Fatalf("snapshot is not valid JPEG: %v", err)
	}
}

func TestFFmpegArgsClipVsSynthetic(t *testing.T) {
	prof := DefaultProfiles()[0]
	rtspBase := "rtsp://127.0.0.1:8554"
	synth := FFmpegArgs(prof, rtspBase)
	joined := strings.Join(synth, " ")
	if !strings.Contains(joined, "testsrc2=size=1280x720:rate=30") || !strings.Contains(joined, "-bf 0") {
		t.Fatalf("unexpected synthetic ffmpeg args: %s", joined)
	}

	clip := filepath.Join(t.TempDir(), "checkout.mp4")
	if err := os.WriteFile(clip, []byte("fake"), 0o600); err != nil {
		t.Fatal(err)
	}
	prof.ClipPath = clip
	loopArgs := FFmpegArgs(prof, rtspBase)
	joinedLoop := strings.Join(loopArgs, " ")
	if !strings.Contains(joinedLoop, "-stream_loop -1") || !strings.Contains(joinedLoop, "-c copy") || !strings.Contains(joinedLoop, "-progress pipe:1") {
		t.Fatalf("unexpected clip-loop ffmpeg args: %s", joinedLoop)
	}
}

func makeMinimalMP4(timescale uint32, duration uint32) []byte {
	// mvhd v0 body: 1 byte version + 3 flags + 4 create + 4 mod + 4 timescale + 4 duration = 20 bytes
	mvhdBody := make([]byte, 20)
	binary.BigEndian.PutUint32(mvhdBody[12:16], timescale)
	binary.BigEndian.PutUint32(mvhdBody[16:20], duration)

	mvhdBox := make([]byte, 8+len(mvhdBody))
	binary.BigEndian.PutUint32(mvhdBox[0:4], uint32(len(mvhdBox)))
	copy(mvhdBox[4:8], "mvhd")
	copy(mvhdBox[8:], mvhdBody)

	moovBox := make([]byte, 8+len(mvhdBox))
	binary.BigEndian.PutUint32(moovBox[0:4], uint32(len(moovBox)))
	copy(moovBox[4:8], "moov")
	copy(moovBox[8:], mvhdBox)
	return moovBox
}

func TestPlaybackTrackerAndEndpoint(t *testing.T) {
	clip := filepath.Join(t.TempDir(), "checkout-main.mp4")
	// 49.767s duration at timescale 1000
	if err := os.WriteFile(clip, makeMinimalMP4(1000, 49767), 0o600); err != nil {
		t.Fatal(err)
	}

	profiles := []ProfileSpec{{
		Token:    "profile_main",
		Name:     "Checkout Main",
		Path:     "checkout-main",
		ClipPath: clip,
		Width:    1280,
		Height:   720,
	}}
	tracker := NewPlaybackTracker(profiles)
	t0 := time.Date(2026, 12, 23, 5, 0, 0, 0, time.UTC)
	tracker.MarkStarted("checkout-main", t0)
	// Ignore malformed/non-time progress lines.
	tracker.RecordProgressLine("checkout-main", "out_time_us=N/A", t0.Add(time.Second))
	tracker.RecordProgressLine("checkout-main", "frame=30", t0.Add(time.Second))
	// 2 full loops (99_534_000 us) + 33_000_000 us = 132_534_000 us
	tracker.RecordProgressLine("checkout-main", "out_time_us=132534000", t0.Add(2*time.Second))

	snap := tracker.Snapshot(t0.Add(2200 * time.Millisecond))
	if len(snap.Profiles) != 1 {
		t.Fatalf("profiles len = %d, want 1", len(snap.Profiles))
	}
	got := snap.Profiles[0]
	if got.ClipDurationUs != 49_767_000 {
		t.Fatalf("ClipDurationUs = %d, want 49767000", got.ClipDurationUs)
	}
	if got.LoopIndex != 2 {
		t.Fatalf("LoopIndex = %d, want 2", got.LoopIndex)
	}
	if got.ClipPositionUs != 33_200_000 {
		t.Fatalf("ClipPositionUs = %d, want 33200000", got.ClipPositionUs)
	}

	cfg := Config{Profiles: profiles}
	ts := httptest.NewServer(NewHandlerWithTracker(cfg, tracker))
	defer ts.Close()

	stateReq, err := http.NewRequestWithContext(context.Background(), http.MethodGet, ts.URL+"/playback/state", nil)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	resp, err := http.DefaultClient.Do(stateReq)
	if err != nil {
		t.Fatalf("GET /playback/state: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", resp.StatusCode)
	}
	var decoded PlaybackStateSnapshot
	if err := json.NewDecoder(resp.Body).Decode(&decoded); err != nil {
		t.Fatalf("decode /playback/state: %v", err)
	}
	if decoded.Service != "onvif-replayer" || len(decoded.Profiles) != 1 || decoded.Profiles[0].Path != "checkout-main" {
		t.Fatalf("unexpected /playback/state payload: %+v", decoded)
	}
}

func TestConfigFromEnvMQTTWiring(t *testing.T) {
	t.Setenv("MQTT_BROKER_ADDR", "")
	t.Setenv("ONVIF_SERIAL_NUMBER", "SYNTH-ONVIF-42")

	cfg, err := ConfigFromEnv()
	if err != nil {
		t.Fatalf("ConfigFromEnv (mqtt disabled): %v", err)
	}
	if cfg.MQTT.Enabled() {
		t.Fatal("expected MQTT emitter to remain opt-in disabled when MQTT_BROKER_ADDR is empty")
	}

	t.Setenv("MQTT_BROKER_ADDR", "broker.example.test:8883")
	t.Setenv("MQTT_CAMERA_SERIALS", "")
	t.Setenv("MQTT_USERNAME", "")
	t.Setenv("MQTT_PASSWORD", "")

	cfg, err = ConfigFromEnv()
	if err != nil {
		t.Fatalf("ConfigFromEnv (mqtt enabled): %v", err)
	}
	if !cfg.MQTT.Enabled() {
		t.Fatal("expected MQTT emitter to be enabled when MQTT_BROKER_ADDR is set")
	}
	if cfg.MQTT.ClientID != "onvif-replayer" {
		t.Fatalf("ClientID = %q, want onvif-replayer", cfg.MQTT.ClientID)
	}
	if len(cfg.MQTT.CameraSerials) != 1 || cfg.MQTT.CameraSerials[0] != "SYNTH-ONVIF-42" {
		t.Fatalf("CameraSerials = %v, want [SYNTH-ONVIF-42]", cfg.MQTT.CameraSerials)
	}

	t.Setenv("MQTT_PASSWORD", "secret-without-user")
	if _, err := ConfigFromEnv(); err == nil {
		t.Fatal("expected ConfigFromEnv to reject MQTT_PASSWORD without MQTT_USERNAME")
	}
}
