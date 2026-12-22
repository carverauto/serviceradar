package main

import (
	"bufio"
	"fmt"
	"net"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type testRTSPConn struct {
	net.Conn
}

func (c *testRTSPConn) Read(p []byte, timeout time.Duration) (int, error) {
	if timeout > 0 {
		_ = c.SetReadDeadline(time.Now().Add(timeout))
	}
	return c.Conn.Read(p)
}

func (c *testRTSPConn) Write(p []byte, timeout time.Duration) (int, error) {
	if timeout > 0 {
		_ = c.SetWriteDeadline(time.Now().Add(timeout))
	}
	return c.Conn.Write(p)
}

func dialTestTCP(endpoint sdk.RTSPEndpoint, timeout time.Duration, _ bool) (sdk.RTSPTransport, error) {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(endpoint.Host, strconv.Itoa(int(endpoint.Port))), timeout)
	if err != nil {
		return nil, err
	}
	return &testRTSPConn{Conn: conn}, nil
}

func startFakeRTSPServer(t *testing.T, validPaths map[string]string) (string, int) {
	t.Helper()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleFakeRTSPConn(conn, validPaths)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	return "127.0.0.1", addr.Port
}

func handleFakeRTSPConn(conn net.Conn, validPaths map[string]string) {
	defer func() { _ = conn.Close() }()
	reader := bufio.NewReader(conn)

	for {
		reqLine, err := reader.ReadString('\n')
		if err != nil {
			return
		}
		parts := strings.Fields(strings.TrimSpace(reqLine))
		if len(parts) < 2 {
			return
		}
		method, target := parts[0], parts[1]

		cseq := "1"
		for {
			hLine, err := reader.ReadString('\n')
			if err != nil {
				return
			}
			hLine = strings.TrimSpace(hLine)
			if hLine == "" {
				break
			}
			if k, v, ok := strings.Cut(hLine, ":"); ok && strings.EqualFold(strings.TrimSpace(k), "CSeq") {
				cseq = strings.TrimSpace(v)
			}
		}

		switch method {
		case "OPTIONS":
			_, _ = fmt.Fprintf(conn, "RTSP/1.0 200 OK\r\nCSeq: %s\r\nPublic: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n\r\n", cseq)
		case "DESCRIBE":
			sdp := ""
			for path, body := range validPaths {
				if strings.HasSuffix(target, path) {
					sdp = body
					break
				}
			}
			if sdp == "" {
				_, _ = fmt.Fprintf(conn, "RTSP/1.0 404 Not Found\r\nCSeq: %s\r\nContent-Length: 0\r\n\r\n", cseq)
				continue
			}
			_, _ = fmt.Fprintf(conn, "RTSP/1.0 200 OK\r\nCSeq: %s\r\nContent-Type: application/sdp\r\nContent-Length: %d\r\n\r\n%s", cseq, len(sdp), sdp)
		default:
			_, _ = fmt.Fprintf(conn, "RTSP/1.0 200 OK\r\nCSeq: %s\r\n\r\n", cseq)
		}
	}
}

func TestCollectInventoryMultiPathAndOmitAddresses(t *testing.T) {
	sdp := strings.Join([]string{
		"v=0",
		"o=- 0 0 IN IP4 127.0.0.1",
		"s=Checkout Register",
		"m=video 0 RTP/AVP 96",
		"a=rtpmap:96 H264/90000",
		"a=framesize:96 1920-1080",
		"a=framerate:30",
		"a=control:trackID=0",
		"",
	}, "\r\n")

	host, port := startFakeRTSPServer(t, map[string]string{
		"/checkout-lane1": sdp,
	})

	raw := fmt.Sprintf(`{
		"host": %q,
		"rtsp_port": %d,
		"cameras": [
			{"id": "checkout-lane1", "display_name": "Checkout Lane 1", "stream_path": "/checkout-lane1"},
			{"id": "missing-lane", "display_name": "Offline Lane", "stream_path": "/offline"}
		]
	}`, host, port)

	cfg, err := decodeConfig([]byte(raw))
	if err != nil {
		t.Fatalf("decodeConfig: %v", err)
	}

	details, total, available, err := collectInventory(cfg, true, dialTestTCP)
	if err != nil {
		t.Fatalf("collectInventory: %v", err)
	}
	if total != 2 || available != 1 {
		t.Fatalf("total=%d available=%d, want 2 and 1", total, available)
	}
	if details.InventoryComplete {
		t.Fatalf("expected inventory_complete=false when one camera is unavailable")
	}

	cam0 := details.CameraDescriptors[0]
	if cam0.AvailabilityStatus != "available" || cam0.CameraID != "checkout-lane1" {
		t.Fatalf("unexpected cam0: %+v", cam0)
	}
	if cam0.SourceURL != "" {
		t.Fatalf("expected source_url omitted, got %q", cam0.SourceURL)
	}
	wantOrigin := fmt.Sprintf("rtsp://%s:%d", host, port)
	if cam0.SourceOrigin != wantOrigin {
		t.Fatalf("source_origin = %q, want %q", cam0.SourceOrigin, wantOrigin)
	}
	if len(cam0.StreamProfiles) != 1 {
		t.Fatalf("expected 1 profile, got %d", len(cam0.StreamProfiles))
	}
	p0 := cam0.StreamProfiles[0]
	if p0.CodecHint != "h264" || !p0.RelayEligible || p0.SourceURLOverride != "" {
		t.Fatalf("unexpected profile: %+v", p0)
	}
	if p0.Metadata["width"] != 1920 || p0.Metadata["height"] != 1080 {
		t.Fatalf("unexpected dimensions metadata: %+v", p0.Metadata)
	}

	cam1 := details.CameraDescriptors[1]
	if cam1.AvailabilityStatus != "unavailable" || cam1.AvailabilityReason == "" {
		t.Fatalf("expected unavailable cam1 with reason, got %+v", cam1)
	}
}

func TestResolveCameraSourceAndEnvelopeTargets(t *testing.T) {
	raw := []byte(`{
		"schema": "serviceradar.plugin_inputs.v1",
		"template": {
			"rtsp_scheme": "rtsp",
			"rtsp_port": 554,
			"stream_path": "/h264/ch1/main/av_stream",
			"sub_stream_path": "/h264/ch1/sub/av_stream",
			"username": "camuser",
			"password": "secret"
		},
		"inputs": [{
			"entity": "devices",
			"items": [{
				"uid": "sr:cam-01",
				"ip": "192.168.10.50",
				"name": "Front Register",
				"serial": "CAM-SERIAL-1"
			}]
		}]
	}`)

	cfg, err := decodeConfig(raw)
	if err != nil {
		t.Fatalf("decodeConfig: %v", err)
	}

	resolved, failClass, err := resolveCameraSource(cfg, sdk.CameraSourceResolutionRequest{
		Schema:          sdk.CameraSourceResolutionRequestSchemaV1,
		VendorCameraID:  "CAM-SERIAL-1",
		VendorProfileID: "sub",
	})
	if err != nil || failClass != "" {
		t.Fatalf("resolveCameraSource failed: err=%v class=%q", err, failClass)
	}
	want := "rtsp://camuser:secret@192.168.10.50/h264/ch1/sub/av_stream"
	if resolved != want {
		t.Fatalf("resolved = %q, want %q", resolved, want)
	}

	_, failClass, err = resolveCameraSource(cfg, sdk.CameraSourceResolutionRequest{
		Schema:         sdk.CameraSourceResolutionRequestSchemaV1,
		VendorCameraID: "unknown-cam",
	})
	if err == nil || failClass != sdk.CameraSourceFailureNotFound {
		t.Fatalf("expected source_not_found for unknown camera, got err=%v class=%q", err, failClass)
	}
}

func TestParseSDPVideoInfoCliprectAndHEVC(t *testing.T) {
	sdp := "v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H265/90000\r\na=cliprect:0,0,720,1280\r\na=framerate:25.0\r\n"
	info := parseSDPVideoInfo([]byte(sdp))
	if info.Codec != "h265" || info.Width != 1280 || info.Height != 720 || info.Framerate != 25.0 {
		t.Fatalf("unexpected sdp info: %+v", info)
	}
}
