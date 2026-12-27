package main

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func TestBuildRTSPURL(t *testing.T) {
	url := buildRTSPURL("10.0.0.5", map[string]string{"resolution": "1280x720", "videocodec": "h264"})
	wantA := "rtsp://10.0.0.5/axis-media/media.amp?resolution=1280x720&videocodec=h264"
	wantB := "rtsp://10.0.0.5/axis-media/media.amp?videocodec=h264&resolution=1280x720"
	if url != wantA && url != wantB {
		t.Fatalf("unexpected URL: %s", url)
	}
}

func TestMapAxisWSEvent(t *testing.T) {
	ack := []byte(`{"apiVersion":"1.0","method":"events:configure","data":{}}`)
	if got := mapAxisWSEvent(ack); got != nil {
		t.Fatalf("expected events:configure ack to be ignored, got %+v", got)
	}

	payload := []byte(`{"apiVersion":"1.0","method":"events:notify","params":{"notification":{"topic":"tns1:Device/IO/VirtualInput","timestamp":1767225600000,"message":{"source":{"input":"1"},"data":{"active":"1"}}}}}`)
	evt := mapAxisWSEvent(payload)
	if evt == nil {
		t.Fatalf("expected event, got nil")
	}
	if evt.Message != "AXIS event: tns1:Device/IO/VirtualInput" {
		t.Fatalf("unexpected event message: %q", evt.Message)
	}
	if evt.Time.UTC().Format(time.RFC3339) != "2026-01-01T00:00:00Z" {
		t.Fatalf("unexpected event time: %v", evt.Time)
	}
	if evt.LogProvider != "axis-camera" || evt.LogName != "vapix_events" {
		t.Fatalf("unexpected log metadata: provider=%q name=%q", evt.LogProvider, evt.LogName)
	}
	if evt.Unmapped == nil {
		t.Fatalf("expected unmapped payload")
	}
	record := sdk.NewOCSFTelemetryRecord(*evt).WithSignalSchemaRef(axisSignalSchemaRef())
	if record.Metadata["serviceradar.signal_schema."+sdk.SignalSchemaMetadataSchemaID] != axisSignalSchemaID {
		t.Fatalf("schema metadata = %#v, want schema id %q", record.Metadata, axisSignalSchemaID)
	}
	if record.Metadata["serviceradar.signal_schema."+sdk.SignalSchemaMetadataDisplayContract] != axisSignalSchemaDisplayContractPath {
		t.Fatalf(
			"display contract metadata = %#v, want %q",
			record.Metadata,
			axisSignalSchemaDisplayContractPath,
		)
	}
}

func TestBuildCameraDescriptors(t *testing.T) {
	descriptors := buildCameraDescriptors(ResultDetails{
		CameraHost: "10.0.0.5",
		DeviceInfo: map[string]string{
			"SerialNumber":    "axis-serial-5",
			"ProductFullName": "AXIS Q1808-LE",
		},
		Streams: []StreamInfo{
			{
				ID:                    "main",
				Protocol:              "rtsp",
				URL:                   "rtsp://10.0.0.5/axis-media/media.amp?videocodec=h264",
				AuthMode:              "digest",
				CredentialReferenceID: "secretref:password:abc123",
				Source:                "streamprofile.cgi",
			},
		},
	})

	if len(descriptors) != 1 {
		t.Fatalf("expected 1 descriptor, got %d", len(descriptors))
	}

	descriptor := descriptors[0]
	if descriptor.DeviceUID != "axis-serial-5" {
		t.Fatalf("unexpected device uid: %s", descriptor.DeviceUID)
	}
	if descriptor.Vendor != "axis" {
		t.Fatalf("unexpected vendor: %s", descriptor.Vendor)
	}
	if descriptor.CameraID != "axis-serial-5" {
		t.Fatalf("unexpected camera id: %s", descriptor.CameraID)
	}
	if descriptor.SourceURL != "rtsp://10.0.0.5/axis-media/media.amp?videocodec=h264" {
		t.Fatalf("unexpected source url: %s", descriptor.SourceURL)
	}
	if len(descriptor.StreamProfiles) != 1 {
		t.Fatalf("expected 1 stream profile, got %d", len(descriptor.StreamProfiles))
	}
	if descriptor.StreamProfiles[0].CodecHint != "h264" {
		t.Fatalf("unexpected codec hint: %s", descriptor.StreamProfiles[0].CodecHint)
	}
	if descriptor.StreamProfiles[0].Metadata["auth_mode"] != "digest" {
		t.Fatalf("unexpected auth mode metadata: %#v", descriptor.StreamProfiles[0].Metadata["auth_mode"])
	}
	if descriptor.StreamProfiles[0].Metadata["credential_reference_id"] != "secretref:password:abc123" {
		t.Fatalf("unexpected credential_reference_id metadata: %#v", descriptor.StreamProfiles[0].Metadata["credential_reference_id"])
	}
	if descriptor.Metadata["plugin_id"] != "axis-camera" {
		t.Fatalf("unexpected plugin_id metadata: %#v", descriptor.Metadata["plugin_id"])
	}
}

func TestAxisEventHeaders(t *testing.T) {
	headers := axisEventHeaders("Basic cm9vdDpzZWNyZXQ=")
	if got := headers["Authorization"]; got != "Basic cm9vdDpzZWNyZXQ=" {
		t.Fatalf("unexpected authorization header: %q", got)
	}

	if got := axisEventHeaders(""); got != nil {
		t.Fatalf("expected nil headers for empty auth, got %#v", got)
	}
}

func TestCollectAxisEventsUsesCredentialFreeWebSocketURL(t *testing.T) {
	originalDial := axisEventWebSocketConnect
	defer func() { axisEventWebSocketConnect = originalDial }()

	var gotURL string
	var gotHeaders map[string]string
	var gotSkipVerify bool
	axisEventWebSocketConnect = func(rawURL string, headers map[string]string, timeout time.Duration, insecureSkipVerify bool) (axisEventWebSocket, error) {
		gotURL = rawURL
		gotHeaders = headers
		gotSkipVerify = insecureSkipVerify
		return &stubAxisEventWebSocket{}, nil
	}

	events, result := collectAxisEvents(
		context.Background(),
		"wss://camera.local/vapix/ws-data-stream?sources=events",
		"Basic cm9vdDpzZWNyZXQ=",
		"",
		2*time.Second,
		true,
	)

	if len(events) != 0 {
		t.Fatalf("expected no events from stub connection, got %d", len(events))
	}
	if result.Error != "" {
		t.Fatalf("unexpected websocket result error: %s", result.Error)
	}
	if gotURL != "wss://camera.local/vapix/ws-data-stream?sources=events" {
		t.Fatalf("unexpected websocket url: %s", gotURL)
	}
	if gotHeaders["Authorization"] != "Basic cm9vdDpzZWNyZXQ=" {
		t.Fatalf("unexpected authorization header: %#v", gotHeaders)
	}
	if !gotSkipVerify {
		t.Fatalf("expected insecureSkipVerify=true to propagate to websocket dialer")
	}
}

func TestBuildSummaryIncludesCollectionError(t *testing.T) {
	summary := buildSummary(ResultDetails{
		Endpoints: []EndpointResult{
			{Path: axisBasicDeviceInfoPath, Status: 401},
		},
		CollectionError: "/axis-cgi/basicdeviceinfo.cgi: HTTP 401",
	})
	if summary != "AXIS unknown-model: 0/1 endpoint checks ok, 0 streams (/axis-cgi/basicdeviceinfo.cgi: HTTP 401)" {
		t.Fatalf("unexpected summary: %q", summary)
	}
}

type stubAxisEventWebSocket struct{}

func (s *stubAxisEventWebSocket) Send([]byte, time.Duration) error { return nil }

func (s *stubAxisEventWebSocket) Recv([]byte, time.Duration) (int, error) { return 0, nil }

func (s *stubAxisEventWebSocket) Close() error { return nil }

func TestBuildAxisStreamSourceURLPrefersRelaySource(t *testing.T) {
	cfg := StreamConfig{
		Config: Config{CameraPluginConfig: sdk.CameraPluginConfig{Host: "10.0.0.5"}},
		Relay: RelayConfig{
			SourceURL: "rtsp://10.0.0.5/axis-media/media.amp?videocodec=h264&stream=1",
		},
	}

	if got := buildAxisStreamSourceURL(cfg); got != cfg.Relay.SourceURL {
		t.Fatalf("expected relay source url, got %s", got)
	}
}

func TestBuildAxisStreamSourceURLFallsBackToDefaultRTSP(t *testing.T) {
	cfg := StreamConfig{Config: Config{CameraPluginConfig: sdk.CameraPluginConfig{Host: "10.0.0.5"}}}

	got := buildAxisStreamSourceURL(cfg)
	want := "rtsp://10.0.0.5/axis-media/media.amp"

	if got != want {
		t.Fatalf("unexpected fallback source url: %s", got)
	}
}

func TestParseAxisTopicFilters(t *testing.T) {
	got := parseAxisTopicFilters("tns1:VideoSource/Motion, tns1:Device/IO/VirtualInput\n tns1:VideoSource/Motion ")

	if len(got) != 2 {
		t.Fatalf("expected 2 unique filters, got %d (%v)", len(got), got)
	}
	if got[0] != "tns1:VideoSource/Motion" {
		t.Fatalf("unexpected first filter: %q", got[0])
	}
	if got[1] != "tns1:Device/IO/VirtualInput" {
		t.Fatalf("unexpected second filter: %q", got[1])
	}
}

func TestBuildHealthMetrics(t *testing.T) {
	metrics := buildHealthMetrics(ResultDetails{
		DeviceInfo: map[string]string{
			"Uptime":      "3600",
			"FreeStorage": "1.5GB",
		},
		Streams: []StreamInfo{
			{ID: "main"},
			{ID: "substream"},
		},
		Endpoints: []EndpointResult{
			{Path: "/axis-cgi/basicdeviceinfo.cgi", Status: 200},
			{Path: "/axis-cgi/apidiscovery.cgi", Status: 200},
			{Path: "/axis-cgi/streamstatus.cgi", Status: 200, Body: "Streams=2\n"},
		},
	}, 1)

	if got := metrics["endpoint_success_total"].Value; got != 3 {
		t.Fatalf("unexpected endpoint_success_total: %v", got)
	}
	if got := metrics["stream_total"].Value; got != 2 {
		t.Fatalf("unexpected stream_total: %v", got)
	}
	if got := metrics["event_total"].Value; got != 1 {
		t.Fatalf("unexpected event_total: %v", got)
	}
	if got := metrics["stream_status_total"].Value; got != 2 {
		t.Fatalf("unexpected stream_status_total: %v", got)
	}
	if got := metrics["uptime_seconds"].Value; got != 3600 {
		t.Fatalf("unexpected uptime_seconds: %v", got)
	}
	if got := metrics["storage_free_bytes"].Value; got != 1610612736 {
		t.Fatalf("unexpected storage_free_bytes: %v", got)
	}
}

func TestDeriveStatusWarnsWhenStreamDiscoveryReturnsNoStreams(t *testing.T) {
	details := ResultDetails{
		DeviceInfo: map[string]string{
			"SerialNumber": "axis-serial-1",
		},
		Endpoints: []EndpointResult{
			{Path: "/axis-cgi/basicdeviceinfo.cgi", Status: 200},
			{Path: "/axis-cgi/streamprofile.cgi?list", Status: 200},
			{Path: "/axis-cgi/streamstatus.cgi", Status: 200, Body: "Streams=0\n"},
		},
	}

	metrics := buildHealthMetrics(details, 0)
	if got := deriveStatus(details, metrics); got != sdk.StatusWarning {
		t.Fatalf("expected warning status, got %v", got)
	}
}

func TestNormalizeStreamAuthMode(t *testing.T) {
	if got := normalizeStreamAuthMode("", ""); got != "none" {
		t.Fatalf("expected none for unauthenticated default, got %q", got)
	}
	if got := normalizeStreamAuthMode("", "secretref:password:abc"); got != "unknown" {
		t.Fatalf("expected unknown when secret ref is present without explicit mode, got %q", got)
	}
	if got := normalizeStreamAuthMode("basic_or_digest", "secretref:password:abc"); got != "unknown" {
		t.Fatalf("expected unknown for legacy basic_or_digest, got %q", got)
	}
	if got := normalizeStreamAuthMode("digest", "secretref:password:abc"); got != "digest" {
		t.Fatalf("expected digest auth mode, got %q", got)
	}
}

func TestNormalizeAPIDiscoveryPayloadRejectsErrorsAndMalformedLists(t *testing.T) {
	rejected := map[string]string{
		"error envelope":           `{"apiVersion":"1.0","error":{"code":4002,"message":"invented"}}`,
		"data without apiList":     `{"apiVersion":"1.0","data":{}}`,
		"entry without version":    `{"apiVersion":"1.0","data":{"apiList":[{"id":"stream-profiles"}]}}`,
		"entry that is not object": `{"apiVersion":"1.0","data":{"apiList":["stream-profiles"]}}`,
	}
	for name, body := range rejected {
		if payload, err := normalizeAPIDiscoveryPayload([]byte(body)); err == nil {
			t.Fatalf("%s: accepted as %#v", name, payload)
		}
	}

	legacy, err := normalizeAPIDiscoveryPayload([]byte(`{"apiVersion":"1.0","apis":{"streamprofile":{"version":"1.0"}}}`))
	if err != nil || legacy["apis"] == nil {
		t.Fatalf("legacy payload = %#v, %v", legacy, err)
	}
}

func TestCollectAxisEventsReportsRejectedSubscription(t *testing.T) {
	originalDial := axisEventWebSocketConnect
	defer func() { axisEventWebSocketConnect = originalDial }()

	axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
		return &scriptedAxisWebSocket{responses: [][]byte{
			[]byte(`{"apiVersion":"1.0","method":"events:configure","error":{"code":2104,"message":"Invalid topic filter"}}`),
		}}, nil
	}

	events, result := collectAxisEvents(context.Background(), "wss://camera.local/vapix/ws-data-stream?sources=events", "", "tns1:Invented", time.Second, false)
	if len(events) != 0 || result.Error == "" || result.Status == 200 {
		t.Fatalf("rejected subscription reported as %+v with %d events", result, len(events))
	}
}

func TestAxisInventoryReportsUnusableDeviceInfo(t *testing.T) {
	vapixError := `{"apiVersion":"1.3","error":{"code":2002,"message":"invented"}}`
	camera := newFakeAxisCamera(map[string]fakeAxisRoute{
		"POST " + axisBasicDeviceInfoPath: {status: http.StatusOK, body: vapixError},
		"GET " + axisBasicDeviceInfoPath:  {status: http.StatusNotFound},
		"POST " + axisAPIDiscoveryPath:    {status: http.StatusOK, body: `{"apiVersion":"1.0","data":{"apiList":[{"id":"basic-device-info","version":"1.3"}]}}`},
	})

	capture := runAxisCheck(t, axisConfig(false), camera)
	var result struct {
		Status  string `json:"status"`
		Summary string `json:"summary"`
		Details string `json:"details"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	if result.Status != string(sdk.StatusCritical) {
		t.Fatalf("status = %q, want CRITICAL", result.Status)
	}
	if details.CollectionError == "" || !strings.Contains(result.Summary, details.CollectionError) {
		t.Fatalf("collection_error = %q, summary = %q", details.CollectionError, result.Summary)
	}
	if details.InventoryComplete {
		t.Fatal("an unreadable camera reported a complete inventory")
	}
}

func TestAxisReadableCameraReportsCompleteInventory(t *testing.T) {
	details := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(true), newFakeAxisCamera(nil)))
	if len(details.CameraDescriptors) == 0 || !details.InventoryComplete {
		t.Fatalf("descriptors = %d, inventory_complete = %v", len(details.CameraDescriptors), details.InventoryComplete)
	}
}

func TestAxisAPIDiscoveryFallsBackToGETWhenPOSTIsRejected(t *testing.T) {
	camera := newFakeAxisCamera(map[string]fakeAxisRoute{
		"POST " + axisAPIDiscoveryPath: {status: http.StatusBadRequest},
		"GET " + axisAPIDiscoveryPath:  {status: http.StatusOK, body: `{"apiVersion":"1.0","apis":{"streamprofile":{"version":"1.0"}}}`},
	})

	report := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(false), camera))
	if report.DiscoveredAPIs["apis"] == nil {
		t.Fatalf("discovered_apis = %#v, want the legacy GET payload", report.DiscoveredAPIs)
	}
	for _, endpoint := range report.Endpoints {
		if endpoint.Path == axisAPIDiscoveryPath && endpoint.Status != http.StatusOK {
			t.Fatalf("api discovery endpoint = %+v, want the GET result", endpoint)
		}
	}
}

func decodeAxisInventoryDetails(t *testing.T, capture sdk.LocalHostCapture) ResultDetails {
	t.Helper()
	var result struct {
		Details string `json:"details"`
	}
	if err := json.Unmarshal(capture.ResultJSON, &result); err != nil {
		t.Fatalf("decode result: %v", err)
	}
	var details ResultDetails
	if err := json.Unmarshal([]byte(result.Details), &details); err != nil {
		t.Fatalf("decode details: %v", err)
	}
	return details
}

func TestAxisCameraIDNeverDerivesFromHostname(t *testing.T) {
	if got := axisCameraID(map[string]string{"ProdType": "Network Camera"}, "cam01.example.com"); got != "" {
		t.Fatalf("hostname must not derive camera id, got %q", got)
	}
	if got := buildCameraDescriptors(ResultDetails{
		CameraHost:     "cam01.example.com",
		CameraEndpoint: "cam01.example.com",
		DeviceInfo:     map[string]string{"ProdType": "Network Camera"},
	}); len(got) != 0 {
		t.Fatalf("hostname-only camera must not emit descriptor, got %+v", got)
	}

	first := buildCameraDescriptors(ResultDetails{
		CameraHost:     "cam01.example.com",
		CameraEndpoint: "cam01.example.com",
		DeviceInfo:     map[string]string{"MACAddress": "00:00:5e:00:53:01"},
	})
	second := buildCameraDescriptors(ResultDetails{
		CameraHost:     "cam01.example.com",
		CameraEndpoint: "cam01.example.com",
		DeviceInfo:     map[string]string{"MACAddress": "00:00:5e:00:53:02"},
	})
	if len(first) != 1 || len(second) != 1 || first[0].CameraID == second[0].CameraID {
		t.Fatalf("same-hostname cameras must stay distinct by MAC: %+v vs %+v", first, second)
	}
}

func TestAxisCameraIDRejectsReservedAndMalformedMACs(t *testing.T) {
	cases := map[string]struct {
		mac  string
		want string
	}{
		"universal mac":     {"00:40:8c:12:34:56", "00408C123456"},
		"all zeros":         {"00:00:00:00:00:00", "192.0.2.21"},
		"broadcast":         {"ff:ff:ff:ff:ff:ff", "192.0.2.21"},
		"too short":         {"00:40:8c:12:34", "192.0.2.21"},
		"non-hex":           {"00:40:8c:12:34:zz", "192.0.2.21"},
		"arbitrary string":  {"not-a-mac", "192.0.2.21"},
		"eui-64 is not mac": {"00:40:8c:ff:fe:12:34:56", "192.0.2.21"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			info := map[string]string{"MACAddress": tc.mac}
			if got := axisCameraID(info, "192.0.2.21"); got != tc.want {
				t.Fatalf("axisCameraID(%q) = %q, want %q", tc.mac, got, tc.want)
			}
			descriptors := buildCameraDescriptors(ResultDetails{CameraHost: "192.0.2.21", CameraEndpoint: "192.0.2.21", DeviceInfo: info})
			if len(descriptors) != 1 || descriptors[0].DeviceUID != tc.want || descriptors[0].CameraID != tc.want {
				t.Fatalf("descriptor ids for %q = %+v, want %q", tc.mac, descriptors, tc.want)
			}
		})
	}

	if got := axisCameraID(map[string]string{"MACAddress": "00:00:00:00:00:00"}, "cam01.example.com"); got != "" {
		t.Fatalf("placeholder MAC on a hostname-only camera must not mint an id, got %q", got)
	}
}

func TestAxisListenerIdentifyRejectsReservedTargetMAC(t *testing.T) {
	var reserved axisListenerState
	reserved.identify(nil, Config{CameraPluginConfig: sdk.CameraPluginConfig{Host: "192.0.2.22"}}, axisTarget{MAC: "00:00:00:00:00:00"}, "")
	if reserved.CameraID != "192.0.2.22" {
		t.Fatalf("reserved target MAC must fall back to the IP, got %q", reserved.CameraID)
	}

	var valid axisListenerState
	valid.identify(nil, Config{CameraPluginConfig: sdk.CameraPluginConfig{Host: "192.0.2.22"}}, axisTarget{MAC: "00-40-8c-12-34-57"}, "")
	if valid.CameraID != "00408C123457" {
		t.Fatalf("valid target MAC must be the camera id, got %q", valid.CameraID)
	}
}

func TestAxisMQTTCameraIDFollowsInventoryIdentity(t *testing.T) {
	withMAC := &fleetCameraState{
		deviceInfo: map[string]string{"MACAddress": "00:40:8c:12:34:58"},
		target:     axisTarget{Host: "cam01.example.com", Serial: "TARGET-SERIAL"},
	}
	if got := withMAC.cameraIDForMQTT(); got != "00408C123458" {
		t.Fatalf("fleet MQTT camera id = %q, want the normalized MAC", got)
	}

	hostnameOnly := &fleetCameraState{
		deviceInfo: map[string]string{"ProdType": "Network Camera"},
		target:     axisTarget{Host: "cam01.example.com"},
	}
	if got := hostnameOnly.cameraIDForMQTT(); got != "" {
		t.Fatalf("hostname must not become an MQTT camera id, got %q", got)
	}

	cfg := Config{MQTTBrokerHost: "broker.example.com"}
	if !needsMQTTClientConfigure(mqttClientStatusData{}, cfg, "00408C123458") {
		t.Fatal("an unconfigured camera with an identity must be configured")
	}
	if !needsMQTTEventConfigure(mqttEventPublicationConfig{}, cfg, "00408C123458") {
		t.Fatal("an unconfigured camera with an identity must get an event publication")
	}
	if got := effectiveMQTTClientID("00408C123458"); got != "axis-00408C123458" {
		t.Fatalf("client id = %q", got)
	}
}

func TestAxisCameraIDSkipsPlaceholderMACForValidAlternateField(t *testing.T) {
	info := map[string]string{
		"MACAddress":                   "00:00:00:00:00:00",
		"root.Network.eth0.MACAddress": "00:40:8C:12:34:59",
	}
	if got := axisCameraID(info, "192.0.2.23"); got != "00408C123459" {
		t.Fatalf("camera id = %q, want the valid alternate MAC", got)
	}
	enrichment := buildEnrichment(ResultDetails{DeviceInfo: info})
	identity, _ := enrichment["identity"].(map[string]string)
	if identity["mac"] != "00408C123459" {
		t.Fatalf("enrichment identity mac = %q, want the valid alternate MAC", identity["mac"])
	}
}

func TestAxisCameraIDUsesIPEndpointWithItsPort(t *testing.T) {
	cases := map[string]string{
		"192.0.2.45:8443":        "192.0.2.45:8443",
		"192.0.2.45:9443":        "192.0.2.45:9443",
		"[2001:db8::45]:8443":    "[2001:db8::45]:8443",
		"2001:db8::46":           "2001:db8::46",
		"[2001:db8::47]":         "2001:db8::47",
		"192.0.2.48":             "192.0.2.48",
		"cam01.example.com:8443": "",
	}
	for host, want := range cases {
		if got := axisCameraID(map[string]string{"ProdType": "Network Camera"}, host); got != want {
			t.Fatalf("axisCameraID(%q) = %q, want %q", host, got, want)
		}
	}
	descriptors := buildCameraDescriptors(ResultDetails{CameraHost: "192.0.2.45:8443", CameraEndpoint: "192.0.2.45:8443", DeviceInfo: map[string]string{"ProdType": "Network Camera"}})
	if len(descriptors) != 1 || descriptors[0].CameraID != "192.0.2.45:8443" {
		t.Fatalf("descriptors = %+v, want one keyed by 192.0.2.45:8443", descriptors)
	}
}

func TestAxisCameraDescriptorCarriesItsHardwareIdentity(t *testing.T) {
	descriptors := buildCameraDescriptors(ResultDetails{
		CameraHost:     "00408C123456",
		CameraEndpoint: "00408C123456",
		DeviceInfo:     map[string]string{"MACAddress": "00:40:8c:12:34:56"},
	})
	if len(descriptors) != 1 || descriptors[0].CameraID != "00408C123456" {
		t.Fatalf("descriptors = %+v, want one keyed by the MAC", descriptors)
	}
	if got := descriptors[0].Metadata["mac_address"]; got != "00408C123456" {
		t.Fatalf("mac_address metadata = %v, want the reported MAC", got)
	}
	if _, ok := descriptors[0].Metadata["serial"]; ok {
		t.Fatal("a camera that reported no serial carries serial metadata")
	}

	withSerial := buildCameraDescriptors(ResultDetails{
		CameraEndpoint: "192.0.2.40",
		DeviceInfo:     map[string]string{"SerialNumber": "INVENTED0040"},
	})
	if len(withSerial) != 1 || withSerial[0].Metadata["serial"] != "INVENTED0040" {
		t.Fatalf("descriptors = %+v, want serial metadata INVENTED0040", withSerial)
	}
}
