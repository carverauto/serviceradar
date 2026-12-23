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

func TestONVIFCameraIdentityProtectionUnderWasm(t *testing.T) {
	wasm := loadBuiltWasm(t, "onvif_camera.wasm")

	type decodedDetails struct {
		InventoryComplete bool   `json:"inventory_complete"`
		CollectionError   string `json:"collection_error"`
		CameraDescriptors []struct {
			DeviceUID          string `json:"device_uid"`
			CameraID           string `json:"camera_id"`
			Vendor             string `json:"vendor"`
			DisplayName        string `json:"display_name"`
			AvailabilityStatus string `json:"availability_status"`
		} `json:"camera_descriptors"`
	}

	decodeResult := func(t *testing.T, final map[string]any) (decodedDetails, map[string]any) {
		t.Helper()
		detailsStr, ok := final["details"].(string)
		if !ok || detailsStr == "" {
			t.Fatalf("missing details string in result: %+v", final)
		}
		var details decodedDetails
		if err := json.Unmarshal([]byte(detailsStr), &details); err != nil {
			t.Fatalf("unmarshal details: %v (raw=%s)", err, detailsStr)
		}
		var raw map[string]any
		if err := json.Unmarshal([]byte(detailsStr), &raw); err != nil {
			t.Fatalf("unmarshal raw details: %v", err)
		}
		return details, raw
	}

	t.Run("unread_device_information_omits_camera_and_reports_critical", func(t *testing.T) {
		cases := []struct {
			name string
			resp wasmHTTPEnvelopeResponse
		}{
			{
				name: "http_503",
				resp: wasmHTTPEnvelopeResponse{Status: http.StatusServiceUnavailable, Body: []byte("unavailable")},
			},
			{
				name: "transport_error",
				resp: wasmHTTPEnvelopeResponse{ErrCode: -5},
			},
			{
				name: "http_401",
				resp: wasmHTTPEnvelopeResponse{Status: http.StatusUnauthorized, Body: []byte("unauthorized")},
			},
			{
				name: "http_200_soap_fault",
				resp: wasmHTTPEnvelopeResponse{
					Status: http.StatusOK,
					Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope">
						<env:Body><env:Fault><env:Code><env:Value>env:Receiver</env:Value></env:Code>
						<env:Reason><env:Text xml:lang="en">Service busy</env:Text></env:Reason></env:Fault></env:Body></env:Envelope>`),
				},
			},
			{
				name: "http_200_html_page",
				resp: wasmHTTPEnvelopeResponse{
					Status: http.StatusOK,
					Body:   []byte(`<html><body><h1>Device is starting</h1></body></html>`),
				},
			},
			{
				name: "http_200_truncated_xml",
				resp: wasmHTTPEnvelopeResponse{
					Status: http.StatusOK,
					Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
						<env:Body><tds:GetDeviceInformationResponse>
							<tds:Manufacturer>ServiceRadar</tds:Manufacturer>
							<tds:Model>Demo-ONVIF-POS-1080</tds:Model>`),
				},
			},
			{
				name: "http_200_empty_body",
				resp: wasmHTTPEnvelopeResponse{Status: http.StatusOK, Body: nil},
			},
		}

		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				host := &wasmHost{
					config: []byte(`{
						"host": "camera01.example.com",
						"scheme": "http",
						"http_port": 8080,
						"username": "admin",
						"password": "example-credential"
					}`),
					httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
						if strings.Contains(req.Body, "GetDeviceInformation") {
							return tc.resp
						}
						return onvifSOAPResponder(t, req)
					},
				}

				host.run(t, wasm, "run_check")
				final := host.results[len(host.results)-1]
				t.Logf("result[%s]: status=%v summary=%v perfdata=%v details=%v",
					tc.name, final["status"], final["summary"], final["perfdata"], final["details"])

				if final["status"] != "CRITICAL" {
					t.Fatalf("status = %v, want CRITICAL", final["status"])
				}
				if final["summary"] != "onvif-camera: 0/1 cameras available" {
					t.Fatalf("summary = %v, want 0/1 cameras available", final["summary"])
				}
				if final["perfdata"] != "onvif_cameras_total=1;;;; onvif_cameras_available=0;;;;" {
					t.Fatalf("perfdata = %v, want total=1 available=0", final["perfdata"])
				}

				details, raw := decodeResult(t, final)
				if details.InventoryComplete {
					t.Fatalf("inventory_complete = true, want false")
				}
				if v, present := raw["inventory_complete"]; !present || v != false {
					t.Fatalf("raw inventory_complete = (%v, present=%v), want (false, true)", v, present)
				}
				rawDescs, ok := raw["camera_descriptors"].([]any)
				if !ok || len(rawDescs) != 0 {
					t.Fatalf("camera_descriptors = %#v, want empty JSON array", raw["camera_descriptors"])
				}
				if !strings.Contains(details.CollectionError, "camera01.example.com") {
					t.Fatalf("collection_error = %q, want it to name camera01.example.com", details.CollectionError)
				}
			})
		}
	})

	t.Run("failure_after_identity_reports_unavailable_under_real_identity", func(t *testing.T) {
		host := &wasmHost{
			config: []byte(`{
				"host": "camera01.example.com",
				"scheme": "http",
				"http_port": 8080,
				"display_name": "Checkout Lane 1",
				"username": "admin",
				"password": "example-credential"
			}`),
			httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
				if strings.Contains(req.Body, "GetProfiles") {
					return wasmHTTPEnvelopeResponse{Status: http.StatusServiceUnavailable, Body: []byte("unavailable")}
				}
				return onvifSOAPResponder(t, req)
			},
		}

		host.run(t, wasm, "run_check")
		final := host.results[len(host.results)-1]
		t.Logf("result[post_identity_failure]: status=%v summary=%v perfdata=%v details=%v",
			final["status"], final["summary"], final["perfdata"], final["details"])

		if final["status"] != "CRITICAL" {
			t.Fatalf("status = %v, want CRITICAL", final["status"])
		}
		if final["summary"] != "onvif-camera: 0/1 cameras available" {
			t.Fatalf("summary = %v, want 0/1 cameras available", final["summary"])
		}
		details, _ := decodeResult(t, final)
		if details.InventoryComplete {
			t.Fatalf("inventory_complete = true, want false")
		}
		if details.CollectionError != "" {
			t.Fatalf("collection_error = %q, want empty when identity was read", details.CollectionError)
		}
		if len(details.CameraDescriptors) != 1 {
			t.Fatalf("camera_descriptors = %+v, want 1 descriptor", details.CameraDescriptors)
		}
		cam := details.CameraDescriptors[0]
		if cam.CameraID != "SR-ONVIF-CHECKOUT-01" || cam.Vendor != "serviceradar" || cam.DeviceUID != "onvif:SR-ONVIF-CHECKOUT-01" || cam.AvailabilityStatus != "unavailable" {
			t.Fatalf("unexpected descriptor: %+v", cam)
		}
	})

	t.Run("multi_camera_partial_outage_omits_only_unread_camera", func(t *testing.T) {
		host := &wasmHost{
			config: []byte(`{
				"schema": "serviceradar.plugin_inputs.v1",
				"template": {
					"scheme": "http",
					"http_port": 8080,
					"username": "admin",
					"password": "example-credential"
				},
				"inputs": [
					{
						"entity": "devices",
						"items": [
							{"host": "camera01.example.com", "name": "Checkout Lane 1"},
							{"host": "camera02.example.com", "name": "Checkout Lane 2"}
						]
					}
				]
			}`),
			httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
				if strings.Contains(req.URL, "camera02.example.com") && strings.Contains(req.Body, "GetDeviceInformation") {
					return wasmHTTPEnvelopeResponse{Status: http.StatusServiceUnavailable, Body: []byte("unavailable")}
				}
				return onvifSOAPResponder(t, req)
			},
		}

		host.run(t, wasm, "run_check")
		final := host.results[len(host.results)-1]
		t.Logf("result[partial_outage]: status=%v summary=%v perfdata=%v details=%v",
			final["status"], final["summary"], final["perfdata"], final["details"])

		if final["status"] != "WARNING" {
			t.Fatalf("status = %v, want WARNING", final["status"])
		}
		if final["summary"] != "onvif-camera: 1/2 cameras available" {
			t.Fatalf("summary = %v, want 1/2 cameras available", final["summary"])
		}
		if final["perfdata"] != "onvif_cameras_total=2;;;; onvif_cameras_available=1;;;;" {
			t.Fatalf("perfdata = %v, want total=2 available=1", final["perfdata"])
		}
		details, _ := decodeResult(t, final)
		if details.InventoryComplete {
			t.Fatalf("inventory_complete = true, want false")
		}
		if len(details.CameraDescriptors) != 1 {
			t.Fatalf("camera_descriptors = %+v, want 1 healthy camera", details.CameraDescriptors)
		}
		cam := details.CameraDescriptors[0]
		if cam.CameraID != "SR-ONVIF-CHECKOUT-01" || cam.Vendor != "serviceradar" || cam.AvailabilityStatus != "available" {
			t.Fatalf("unexpected healthy descriptor: %+v", cam)
		}
		if !strings.Contains(details.CollectionError, "camera02.example.com") || strings.Contains(details.CollectionError, "camera01.example.com") {
			t.Fatalf("collection_error = %q, want only camera02.example.com", details.CollectionError)
		}
	})

	t.Run("empty_serial_in_valid_response_keeps_fallback_order", func(t *testing.T) {
		for _, tc := range []struct {
			name       string
			devInfoXML string
			netIfaces  string
			wantCamID  string
			wantVendor string
		}{
			{
				name: "falls_back_to_mac",
				devInfoXML: `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
					<env:Body><tds:GetDeviceInformationResponse>
						<tds:Manufacturer>ServiceRadar</tds:Manufacturer>
						<tds:Model>Demo-ONVIF-POS-1080</tds:Model>
						<tds:SerialNumber></tds:SerialNumber>
					</tds:GetDeviceInformationResponse></env:Body></env:Envelope>`,
				wantCamID:  "02:53:52:00:01:01",
				wantVendor: "serviceradar",
			},
			{
				name: "falls_back_to_host_when_mac_absent",
				devInfoXML: `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
					<env:Body><tds:GetDeviceInformationResponse/></env:Body></env:Envelope>`,
				netIfaces: `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
					<env:Body><tds:GetNetworkInterfacesResponse/></env:Body></env:Envelope>`,
				wantCamID:  "10.0.0.25",
				wantVendor: "onvif",
			},
		} {
			t.Run(tc.name, func(t *testing.T) {
				host := &wasmHost{
					config: []byte(`{
						"host": "10.0.0.25",
						"scheme": "http",
						"http_port": 8080,
						"username": "admin",
						"password": "example-credential"
					}`),
					httpEnvelope: func(t *testing.T, req wasmHTTPRequest) wasmHTTPEnvelopeResponse {
						if strings.Contains(req.Body, "GetDeviceInformation") {
							return wasmHTTPEnvelopeResponse{Status: http.StatusOK, Body: []byte(tc.devInfoXML)}
						}
						if tc.netIfaces != "" && strings.Contains(req.Body, "GetNetworkInterfaces") {
							return wasmHTTPEnvelopeResponse{Status: http.StatusOK, Body: []byte(tc.netIfaces)}
						}
						return onvifSOAPResponder(t, req)
					},
				}

				host.run(t, wasm, "run_check")
				final := host.results[len(host.results)-1]
				t.Logf("result[%s]: status=%v summary=%v details=%v",
					tc.name, final["status"], final["summary"], final["details"])

				if final["status"] != "OK" {
					t.Fatalf("status = %v, want OK", final["status"])
				}
				details, _ := decodeResult(t, final)
				if !details.InventoryComplete || details.CollectionError != "" {
					t.Fatalf("unexpected inventory state: complete=%v err=%q", details.InventoryComplete, details.CollectionError)
				}
				if len(details.CameraDescriptors) != 1 {
					t.Fatalf("camera_descriptors = %+v, want 1", details.CameraDescriptors)
				}
				cam := details.CameraDescriptors[0]
				if cam.CameraID != tc.wantCamID || cam.Vendor != tc.wantVendor || cam.AvailabilityStatus != "available" {
					t.Fatalf("got camera_id=%q vendor=%q status=%q, want %q %q available",
						cam.CameraID, cam.Vendor, cam.AvailabilityStatus, tc.wantCamID, tc.wantVendor)
				}
			})
		}
	})
}
