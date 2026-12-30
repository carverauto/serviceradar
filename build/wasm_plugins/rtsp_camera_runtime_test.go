package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"
)

// servePipeRTSP answers RTSP requests. When there is media it follows the PLAY
// response, the first element in the same write, and then the connection closes.
func servePipeRTSP(conn net.Conn, sdp string, media [][]byte) {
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
		method := parts[0]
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
			_, _ = fmt.Fprintf(conn, "RTSP/1.0 200 OK\r\nCSeq: %s\r\nContent-Type: application/sdp\r\nContent-Length: %d\r\n\r\n%s", cseq, len(sdp), sdp)
		default:
			response := fmt.Sprintf("RTSP/1.0 200 OK\r\nCSeq: %s\r\nSession: synthetic\r\n\r\n", cseq)
			if method != "PLAY" || len(media) == 0 {
				_, _ = conn.Write([]byte(response))
				continue
			}
			for i, data := range media {
				if i == 0 {
					data = append([]byte(response), data...)
				}
				if _, err := conn.Write(data); err != nil {
					return
				}
			}
			return
		}
	}
}

func TestRTSPCameraInventoryAndSourceResolutionUnderWasm(t *testing.T) {
	sdp := "v=0\r\no=- 0 0 IN IP4 10.0.0.10\r\ns=Register\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=framesize:96 1280-720\r\na=control:trackID=0\r\n"

	host := &wasmHost{
		config: []byte(`{
			"host": "10.0.0.10",
			"rtsp_port": 8554,
			"_serviceradar_camera_stream_addresses": "omit",
			"cameras": [
				{"id": "checkout-lane1", "display_name": "Checkout Lane 1", "stream_path": "/checkout-lane1"}
			]
		}`),
		tcpDial: func(t *testing.T, targetHost string, port uint16, _ time.Duration) (net.Conn, int32) {
			t.Helper()
			if targetHost != "10.0.0.10" || port != 8554 {
				t.Fatalf("unexpected tcp dial %s:%d", targetHost, port)
			}
			client, server := net.Pipe()
			go servePipeRTSP(server, sdp, nil)
			return client, 0
		},
	}

	host.run(t, loadBuiltWasm(t, "rtsp_camera.wasm"), "run_check")

	final := host.results[len(host.results)-1]
	if final["status"] != "OK" {
		t.Fatalf("result status = %v, summary = %v", final["status"], final["summary"])
	}
	detailsStr, _ := final["details"].(string)
	var details struct {
		InventoryComplete bool `json:"inventory_complete"`
		CameraDescriptors []struct {
			CameraID           string `json:"camera_id"`
			AvailabilityStatus string `json:"availability_status"`
			SourceURL          string `json:"source_url"`
			SourceOrigin       string `json:"source_origin"`
		} `json:"camera_descriptors"`
	}
	if err := json.Unmarshal([]byte(detailsStr), &details); err != nil {
		t.Fatalf("unmarshal details: %v", err)
	}
	if !details.InventoryComplete || len(details.CameraDescriptors) != 1 {
		t.Fatalf("unexpected details: %+v", details)
	}
	cam := details.CameraDescriptors[0]
	if cam.CameraID != "checkout-lane1" || cam.AvailabilityStatus != "available" || cam.SourceURL != "" || cam.SourceOrigin != "rtsp://10.0.0.10:8554" {
		t.Fatalf("unexpected descriptor: %+v", cam)
	}

	resolveHost := &wasmHost{
		config: []byte(`{
			"host": "10.0.0.10",
			"rtsp_port": 8554,
			"cameras": [
				{"id": "checkout-lane1", "stream_path": "/checkout-lane1"}
			],
			"_serviceradar_camera_source_resolution_request": {
				"schema": "serviceradar.camera_source_resolution_request.v1",
				"vendor_camera_id": "checkout-lane1",
				"vendor_profile_id": "main"
			}
		}`),
	}
	resolveHost.run(t, loadBuiltWasm(t, "rtsp_camera.wasm"), "run_check")
	resFinal := resolveHost.results[len(resolveHost.results)-1]
	if resFinal["schema"] != "serviceradar.camera_source_resolution.v1" {
		t.Fatalf("resolve schema = %v, full = %+v", resFinal["schema"], resFinal)
	}
	if resFinal["url"] != "rtsp://10.0.0.10:8554/checkout-lane1" {
		t.Fatalf("resolve url = %v, want rtsp://10.0.0.10:8554/checkout-lane1", resFinal["url"])
	}
}
