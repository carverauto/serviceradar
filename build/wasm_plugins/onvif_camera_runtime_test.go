package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func onvifSOAPResponder(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
	t.Helper()
	body := req.Body
	if !strings.Contains(body, "<wsse:Username>admin</wsse:Username>") || !strings.Contains(body, "PasswordDigest") {
		return wasmHTTPEnvelopeResponse{Status: http.StatusUnauthorized, Body: []byte("unauthorized")}
	}
	switch {
	case strings.Contains(body, "GetDeviceInformation"):
		return wasmHTTPEnvelopeResponse{
			Status: http.StatusOK,
			Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
				<env:Body><tds:GetDeviceInformationResponse>
					<tds:Manufacturer>ServiceRadar</tds:Manufacturer>
					<tds:Model>Demo-ONVIF-POS-1080</tds:Model>
					<tds:FirmwareVersion>1.0.0-demo</tds:FirmwareVersion>
					<tds:SerialNumber>SR-ONVIF-CHECKOUT-01</tds:SerialNumber>
					<tds:HardwareId>sr-onvif-v1</tds:HardwareId>
				</tds:GetDeviceInformationResponse></env:Body></env:Envelope>`),
		}
	case strings.Contains(body, "GetCapabilities"):
		return wasmHTTPEnvelopeResponse{
			Status: http.StatusOK,
			Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
				<env:Body><tds:GetCapabilitiesResponse><tds:Capabilities>
					<tt:Media><tt:XAddr>http://10.0.0.25:8080/onvif/media_service</tt:XAddr></tt:Media>
				</tds:Capabilities></tds:GetCapabilitiesResponse></env:Body></env:Envelope>`),
		}
	case strings.Contains(body, "GetNetworkInterfaces"):
		return wasmHTTPEnvelopeResponse{
			Status: http.StatusOK,
			Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
				<env:Body><tds:GetNetworkInterfacesResponse><tds:NetworkInterfaces token="eth0">
					<tt:Info><tt:HwAddress>02:53:52:00:01:01</tt:HwAddress></tt:Info>
				</tds:NetworkInterfaces></tds:GetNetworkInterfacesResponse></env:Body></env:Envelope>`),
		}
	case strings.Contains(body, "GetProfiles"):
		return wasmHTTPEnvelopeResponse{
			Status: http.StatusOK,
			Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
				<env:Body><trt:GetProfilesResponse>
					<trt:Profiles token="profile_main">
						<tt:Name>Checkout Main</tt:Name>
						<tt:VideoEncoderConfiguration token="vec_main">
							<tt:Encoding>H264</tt:Encoding>
							<tt:Resolution><tt:Width>1280</tt:Width><tt:Height>720</tt:Height></tt:Resolution>
							<tt:RateControl><tt:FrameRateLimit>30</tt:FrameRateLimit><tt:BitrateLimit>2048</tt:BitrateLimit></tt:RateControl>
						</tt:VideoEncoderConfiguration>
					</trt:Profiles>
				</trt:GetProfilesResponse></env:Body></env:Envelope>`),
		}
	case strings.Contains(body, "GetStreamUri"):
		return wasmHTTPEnvelopeResponse{
			Status: http.StatusOK,
			Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
				<env:Body><trt:GetStreamUriResponse><trt:MediaUri><tt:Uri>rtsp://10.0.0.25:8554/checkout-main</tt:Uri></trt:MediaUri></trt:GetStreamUriResponse></env:Body></env:Envelope>`),
		}
	default:
		return wasmHTTPEnvelopeResponse{Status: http.StatusBadRequest, Body: []byte("unexpected action")}
	}
}

func TestONVIFCameraInventoryAndSourceResolutionUnderWasm(t *testing.T) {
	host := &wasmHost{
		config: []byte(`{
			"host": "10.0.0.25",
			"scheme": "http",
			"http_port": 8080,
			"username": "admin",
			"password": "example-credential",
			"_serviceradar_camera_stream_addresses": "omit"
		}`),
		httpEnvelope: onvifSOAPResponder,
	}

	host.run(t, loadBuiltWasm(t, "onvif_camera.wasm"), "run_check")

	final := host.results[len(host.results)-1]
	if final["status"] != "OK" {
		t.Fatalf("result status = %v, summary = %v", final["status"], final["summary"])
	}
	detailsStr, _ := final["details"].(string)
	var details struct {
		InventoryComplete bool `json:"inventory_complete"`
		CameraDescriptors []struct {
			CameraID           string `json:"camera_id"`
			Vendor             string `json:"vendor"`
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
	if cam.CameraID != "SR-ONVIF-CHECKOUT-01" || cam.AvailabilityStatus != "available" || cam.SourceURL != "" || cam.SourceOrigin != "rtsp://10.0.0.25:8554" {
		t.Fatalf("unexpected descriptor: %+v", cam)
	}

	const (
		testUser = "admin"
		testPass = "example-credential"
	)
	resolveHost := &wasmHost{
		config: []byte(`{
			"host": "10.0.0.25",
			"scheme": "http",
			"http_port": 8080,
			"username": "` + testUser + `",
			"password": "` + testPass + `",
			"_serviceradar_camera_source_resolution_request": {
				"schema": "serviceradar.camera_source_resolution_request.v1",
				"vendor_camera_id": "SR-ONVIF-CHECKOUT-01",
				"vendor_profile_id": "profile_main"
			}
		}`),
		httpEnvelope: onvifSOAPResponder,
	}
	resolveHost.run(t, loadBuiltWasm(t, "onvif_camera.wasm"), "run_check")
	resFinal := resolveHost.results[len(resolveHost.results)-1]
	if resFinal["schema"] != "serviceradar.camera_source_resolution.v1" {
		t.Fatalf("resolve schema = %v, full = %+v", resFinal["schema"], resFinal)
	}
	wantURI := "rtsp://" + testUser + ":" + testPass + "@10.0.0.25:8554/checkout-main"
	if resFinal["url"] != wantURI {
		t.Fatalf("resolve url = %v, want %s", resFinal["url"], wantURI)
	}
}
