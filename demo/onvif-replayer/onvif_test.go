package onvifreplayer

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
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
	if !strings.Contains(joinedLoop, "-stream_loop -1") || !strings.Contains(joinedLoop, "-c copy") {
		t.Fatalf("unexpected clip-loop ffmpeg args: %s", joinedLoop)
	}
}
