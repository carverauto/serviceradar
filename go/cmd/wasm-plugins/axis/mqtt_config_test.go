package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type mockMQTTEventFilter struct {
	TopicFilter string `json:"topicFilter"`
	QoS         int    `json:"qos"`
	Retain      string `json:"retain"`
}

type mockMQTTCamera struct {
	mu                     sync.Mutex
	serial                 string
	mac                    string
	model                  string
	mqttClientHTTPStatus   int
	mqttEventHTTPStatus    int
	activateHTTPStatus     int
	eventGetHTTPStatus     int
	mutationBody           string
	clientState            string
	connectionStatus       string
	serverProtocol         string
	serverHost             string
	serverPort             int
	username               string
	password               string
	clientID               string
	validateServerCert     bool
	eventTopicPrefixMode   string
	eventCustomTopicPrefix string
	eventFilters           []mockMQTTEventFilter
	eventIncludeCondition  bool
	eventIncludeSerial     bool
	apiErrorEchoSecret     string
	methodsCalled          []string
}

func (m *mockMQTTCamera) handle(_ context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
	parsed, err := url.Parse(req.URL)
	if err != nil {
		return nil, err
	}
	method := strings.ToUpper(req.Method)

	switch {
	case method == http.MethodPost && parsed.Path == axisBasicDeviceInfoPath:
		body, _ := json.Marshal(map[string]any{
			"apiVersion": "1.3",
			"data": map[string]any{
				"propertyList": map[string]string{
					"Brand":        "AXIS",
					"ProdNbr":      m.model,
					"ProdFullName": "AXIS " + m.model,
					"Version":      "11.11.0",
					"SerialNumber": m.serial,
				},
			},
		})
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}, nil

	case method == http.MethodGet && parsed.RequestURI() == axisParamDeviceInfoPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body:   []byte("root.Network.eth0.MACAddress=" + m.mac + "\n"),
		}, nil

	case method == http.MethodPost && parsed.Path == axisAPIDiscoveryPath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body:   []byte(`{"apiVersion":"1.1","data":{"apiList":[{"id":"basic-device-info","version":"1.3"},{"id":"mqtt-client","version":"1.0"}]}}`),
		}, nil

	case method == http.MethodPost && parsed.Path == axisStreamProfilePath:
		return &sdk.HTTPResponse{
			Status: http.StatusOK,
			Body:   []byte(`{"apiVersion":"1.0","method":"list","data":{"streamProfile":[],"maxProfiles":26}}`),
		}, nil

	case method == http.MethodPost && parsed.Path == axisMQTTClientPath:
		return m.handleMQTTClient(req.Body), nil

	case method == http.MethodPost && parsed.Path == axisMQTTEventPath:
		return m.handleMQTTEvent(req.Body), nil

	default:
		return &sdk.HTTPResponse{Status: http.StatusMethodNotAllowed}, nil
	}
}

func (m *mockMQTTCamera) handleMQTTClient(rawBody []byte) *sdk.HTTPResponse {
	m.mu.Lock()
	defer m.mu.Unlock()

	if m.mqttClientHTTPStatus != 0 {
		m.methodsCalled = append(m.methodsCalled, "client:http-"+http.StatusText(m.mqttClientHTTPStatus))
		return &sdk.HTTPResponse{Status: m.mqttClientHTTPStatus}
	}

	var rpc struct {
		Method string         `json:"method"`
		Params map[string]any `json:"params"`
	}
	_ = json.Unmarshal(rawBody, &rpc)
	m.methodsCalled = append(m.methodsCalled, "client:"+rpc.Method)

	if m.apiErrorEchoSecret != "" && rpc.Method == "configureClient" {
		body, _ := json.Marshal(map[string]any{
			"apiVersion": "1.0",
			"error": map[string]any{
				"code":    4001,
				"message": "rejected secret " + m.apiErrorEchoSecret,
			},
		})
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}
	}

	switch rpc.Method {
	case "getClientStatus":
		state := m.clientState
		if state == "" {
			state = "inactive"
		}
		connStatus := m.connectionStatus
		if connStatus == "" {
			connStatus = "disconnected"
			if state == "active" {
				connStatus = "connected"
			}
		}
		body, _ := json.Marshal(map[string]any{
			"apiVersion": "1.0",
			"data": map[string]any{
				"status": map[string]any{
					"state":            state,
					"connectionStatus": connStatus,
				},
				"config": map[string]any{
					"server": map[string]any{
						"protocol": m.serverProtocol,
						"host":     m.serverHost,
						"port":     m.serverPort,
					},
					"username": m.username,
					"clientId": m.clientID,
					"ssl": map[string]any{
						"validateServerCert": m.validateServerCert,
					},
				},
			},
		})
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}

	case "configureClient":
		if srv, ok := rpc.Params["server"].(map[string]any); ok {
			m.serverProtocol, _ = srv["protocol"].(string)
			m.serverHost, _ = srv["host"].(string)
			if p, ok := srv["port"].(float64); ok {
				m.serverPort = int(p)
			}
		}
		m.username, _ = rpc.Params["username"].(string)
		m.password, _ = rpc.Params["password"].(string)
		m.clientID, _ = rpc.Params["clientId"].(string)
		if ssl, ok := rpc.Params["ssl"].(map[string]any); ok {
			if v, ok := ssl["validateServerCert"].(bool); ok {
				m.validateServerCert = v
			}
		}
		return m.mutationResponse(rpc.Method)

	case "activateClient":
		if m.activateHTTPStatus != 0 {
			return &sdk.HTTPResponse{Status: m.activateHTTPStatus}
		}
		m.clientState = "active"
		return m.mutationResponse(rpc.Method)

	default:
		return &sdk.HTTPResponse{Status: http.StatusBadRequest}
	}
}

func (m *mockMQTTCamera) handleMQTTEvent(rawBody []byte) *sdk.HTTPResponse {
	m.mu.Lock()
	defer m.mu.Unlock()

	if m.mqttEventHTTPStatus != 0 {
		m.methodsCalled = append(m.methodsCalled, "event:http-"+http.StatusText(m.mqttEventHTTPStatus))
		return &sdk.HTTPResponse{Status: m.mqttEventHTTPStatus}
	}

	var rpc struct {
		Method string         `json:"method"`
		Params map[string]any `json:"params"`
	}
	_ = json.Unmarshal(rawBody, &rpc)
	m.methodsCalled = append(m.methodsCalled, "event:"+rpc.Method)

	switch rpc.Method {
	case "getEventPublicationConfig":
		if m.eventGetHTTPStatus != 0 {
			return &sdk.HTTPResponse{Status: m.eventGetHTTPStatus}
		}
		filters := m.eventFilters
		if filters == nil {
			filters = []mockMQTTEventFilter{}
		}
		body, _ := json.Marshal(map[string]any{
			"apiVersion": "1.0",
			"method":     rpc.Method,
			"data": map[string]any{
				"eventPublicationConfig": map[string]any{
					"topicPrefix":                  m.eventTopicPrefixMode,
					"customTopicPrefix":            m.eventCustomTopicPrefix,
					"appendEventTopic":             true,
					"includeConditionName":         m.eventIncludeCondition,
					"includeSerialNumberInPayload": m.eventIncludeSerial,
					"eventFilterList":              filters,
				},
			},
		})
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}

	case "configureEventPublication":
		var params struct {
			TopicPrefix                  string                `json:"topicPrefix"`
			CustomTopicPrefix            string                `json:"customTopicPrefix"`
			IncludeConditionName         bool                  `json:"includeConditionName"`
			IncludeSerialNumberInPayload bool                  `json:"includeSerialNumberInPayload"`
			EventFilterList              []mockMQTTEventFilter `json:"eventFilterList"`
		}
		raw, _ := json.Marshal(rpc.Params)
		_ = json.Unmarshal(raw, &params)
		m.eventTopicPrefixMode = params.TopicPrefix
		m.eventCustomTopicPrefix = params.CustomTopicPrefix
		m.eventIncludeCondition = params.IncludeConditionName
		m.eventIncludeSerial = params.IncludeSerialNumberInPayload
		m.eventFilters = params.EventFilterList
		return m.mutationResponse(rpc.Method)

	default:
		return &sdk.HTTPResponse{Status: http.StatusBadRequest}
	}
}

// mutationResponse answers a VAPIX JSON-RPC mutation the way AXIS OS does: the
// envelope echoes the method. mutationBody overrides it to simulate a proxy or
// a malformed reply.
func (m *mockMQTTCamera) mutationResponse(method string) *sdk.HTTPResponse {
	if m.mutationBody != "" {
		return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(m.mutationBody)}
	}
	body, _ := json.Marshal(map[string]any{"apiVersion": "1.0", "method": method, "data": map[string]any{}})
	return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}
}

func TestAxisEventModeRouting(t *testing.T) {
	cases := []struct {
		name           string
		eventMode      string
		wantEventMode  string
		collectEvents  bool
		wantWSConnect  bool
		wantMQTTCalled bool
	}{
		{
			name:           "omitted defaults to pull_websocket",
			eventMode:      "",
			wantEventMode:  axisEventModePullWebSocket,
			collectEvents:  true,
			wantWSConnect:  true,
			wantMQTTCalled: false,
		},
		{
			name:           "explicit pull_websocket opens websocket",
			eventMode:      "pull_websocket",
			wantEventMode:  axisEventModePullWebSocket,
			collectEvents:  true,
			wantWSConnect:  true,
			wantMQTTCalled: false,
		},
		{
			name:           "mqtt_push suppresses websocket even when collect_events is true",
			eventMode:      "mqtt_push",
			wantEventMode:  axisEventModeMQTTPush,
			collectEvents:  true,
			wantWSConnect:  false,
			wantMQTTCalled: true,
		},
		{
			name:           "disabled suppresses both websocket and mqtt",
			eventMode:      "disabled",
			wantEventMode:  axisEventModeDisabled,
			collectEvents:  true,
			wantWSConnect:  false,
			wantMQTTCalled: false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			origDial := axisEventWebSocketConnect
			defer func() { axisEventWebSocketConnect = origDial }()

			wsCalled := false
			axisEventWebSocketConnect = func(string, map[string]string, time.Duration, bool) (axisEventWebSocket, error) {
				wsCalled = true
				return &stubAxisEventWebSocket{}, nil
			}

			cam := &mockMQTTCamera{
				serial:      "02005E100040",
				mac:         "02:00:5E:10:00:40",
				model:       "P3999-TEST",
				clientState: "active",
			}

			cfgJSON, _ := json.Marshal(map[string]any{
				"host":             "192.0.2.40",
				"scheme":           "https",
				"username":         "synth-user",
				"password":         "synth-pass",
				"discover_streams": true,
				"collect_events":   tc.collectEvents,
				"event_mode":       tc.eventMode,
			})

			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON:  cfgJSON,
				HTTPHandler: cam.handle,
			}, func() error {
				run_check()
				return nil
			})
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}

			if wsCalled != tc.wantWSConnect {
				t.Fatalf("wsCalled = %v, want %v", wsCalled, tc.wantWSConnect)
			}
			mqttCalled := len(cam.methodsCalled) > 0
			if mqttCalled != tc.wantMQTTCalled {
				t.Fatalf("mqttCalled = %v (%v), want %v", mqttCalled, cam.methodsCalled, tc.wantMQTTCalled)
			}

			var result struct {
				Status string `json:"status"`
			}
			_ = json.Unmarshal(capture.ResultJSON, &result)
			if result.Status != string(sdk.StatusOK) {
				t.Fatalf("status = %q, want OK", result.Status)
			}

			details := decodeAxisInventoryDetails(t, capture)
			if len(details.CameraDescriptors) != 1 {
				t.Fatalf("camera descriptors = %d, want 1", len(details.CameraDescriptors))
			}
			descMeta := details.CameraDescriptors[0].Metadata
			if descMeta["event_mode"] != tc.wantEventMode {
				t.Fatalf("descriptor metadata event_mode = %v, want %q", descMeta["event_mode"], tc.wantEventMode)
			}
			if tc.wantEventMode == axisEventModeMQTTPush {
				if descMeta["mqtt_connection_status"] != "connected" {
					t.Fatalf("mqtt_push descriptor mqtt_connection_status = %v, want connected", descMeta["mqtt_connection_status"])
				}
			} else if _, exists := descMeta["mqtt_connection_status"]; exists {
				t.Fatalf("%s descriptor must not carry mqtt_connection_status", tc.wantEventMode)
			}
		})
	}
}

func TestAxisMQTTPushCustomerManagedIsReadOnly(t *testing.T) {
	cam := &mockMQTTCamera{
		serial:      "02005E100041",
		mac:         "02:00:5E:10:00:41",
		model:       "Q1999-TEST",
		clientState: "active",
	}

	cfgJSON, _ := json.Marshal(map[string]any{
		"host":                      "192.0.2.41",
		"scheme":                    "https",
		"event_mode":                "mqtt_push",
		"manage_camera_mqtt_config": false,
	})

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  cfgJSON,
		HTTPHandler: cam.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	if got := strings.Join(cam.methodsCalled, ","); got != "client:getClientStatus" {
		t.Fatalf("customer-managed mqtt_push called %q, want only read-only client:getClientStatus", got)
	}

	details := decodeAxisInventoryDetails(t, capture)
	if details.Metadata["mqtt_client_state"] != "active" {
		t.Fatalf("mqtt_client_state = %v, want active", details.Metadata["mqtt_client_state"])
	}
	if details.Health["mqtt_client_active"] != 1 {
		t.Fatalf("health.mqtt_client_active = %v, want 1", details.Health["mqtt_client_active"])
	}
}

func TestAxisMQTTPushDeclarativeReconciliationIsIdempotent(t *testing.T) {
	cam := &mockMQTTCamera{
		serial:      "02005E100042",
		mac:         "02:00:5E:10:00:42",
		model:       "P3999-TEST",
		clientState: "inactive",
	}

	cfgJSON, _ := json.Marshal(map[string]any{
		"host":                      "192.0.2.42",
		"scheme":                    "https",
		"event_mode":                "mqtt_push",
		"manage_camera_mqtt_config": true,
		"mqtt_broker_host":          "nats-leaf.site-alpha.test",
		"mqtt_broker_port":          8883,
		"mqtt_use_tls":              true,
		"mqtt_username":             "axis-site-alpha",
		"mqtt_password":             "invented-mqtt-pass",
		"mqtt_site_id":              "site-alpha",
		"event_topic_filters":       "tns1:VideoSource/Motion",
		"mqtt_qos":                  0,
	})

	// Pass 1: unconfigured camera must be configured, activated, and event-configured.
	capture1, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  cfgJSON,
		HTTPHandler: cam.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("pass 1 RunLocalHost: %v", err)
	}

	wantPass1 := "client:getClientStatus,client:configureClient,client:activateClient,event:getEventPublicationConfig,event:configureEventPublication"
	if got := strings.Join(cam.methodsCalled, ","); got != wantPass1 {
		t.Fatalf("pass 1 methods = %q, want %q", got, wantPass1)
	}
	if cam.serverProtocol != "ssl" || cam.serverHost != "nats-leaf.site-alpha.test" || cam.serverPort != 8883 {
		t.Fatalf("reconciled server = %s://%s:%d", cam.serverProtocol, cam.serverHost, cam.serverPort)
	}
	if cam.eventCustomTopicPrefix != "mqtt/events/axis/site-alpha/02005E100042" {
		t.Fatalf("event topic prefix = %q", cam.eventCustomTopicPrefix)
	}
	if cam.clientState != "active" {
		t.Fatalf("clientState = %q, want active", cam.clientState)
	}
	if strings.Contains(string(capture1.ResultJSON), "invented-mqtt-pass") {
		t.Fatal("pass 1 result JSON leaked mqtt_password")
	}

	// Pass 2: already-reconciled camera must be a read-only no-op.
	cam.methodsCalled = nil
	_, err = sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  cfgJSON,
		HTTPHandler: cam.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("pass 2 RunLocalHost: %v", err)
	}

	wantPass2 := "client:getClientStatus,event:getEventPublicationConfig"
	if got := strings.Join(cam.methodsCalled, ","); got != wantPass2 {
		t.Fatalf("pass 2 (steady state) methods = %q, want read-only %q", got, wantPass2)
	}
}

func TestAxisMQTTPushDegradesGracefullyOnUnsupportedFirmware(t *testing.T) {
	for _, statusCode := range []int{http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented} {
		t.Run(http.StatusText(statusCode), func(t *testing.T) {
			camOld := &mockMQTTCamera{
				serial:               "02005E100051",
				mac:                  "02:00:5E:10:00:51",
				model:                "M1065-OLD",
				mqttClientHTTPStatus: statusCode,
			}
			camNew := &mockMQTTCamera{
				serial:      "02005E100052",
				mac:         "02:00:5E:10:00:52",
				model:       "P3999-NEW",
				clientState: "inactive",
			}

			router := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				parsed, _ := url.Parse(req.URL)
				if parsed.Hostname() == "192.0.2.51" {
					return camOld.handle(ctx, req)
				}
				return camNew.handle(ctx, req)
			}

			var streamed []CameraDescriptor
			installNativeHostABI(t, &nativeHostABIHooks{
				getTargetPage: paginatedTargetPageHandler([]map[string]any{
					{"uid": "sr:cam-51", "ip": "192.0.2.51"},
					{"uid": "sr:cam-52", "ip": "192.0.2.52"},
				}),
				httpRequestBatch: batchHTTPHandlerFromSingle(router, nil),
				emitInventoryBatch: func(payload []byte) int32 {
					var batch inventoryBatchPayload
					if err := json.Unmarshal(payload, &batch); err != nil {
						return hostErrCodeInvalid
					}
					streamed = append(streamed, batch.CameraDescriptors...)
					return hostErrCodeOK
				},
			})

			rawCfg, _ := json.Marshal(map[string]any{
				"schema": sdk.PluginInputsSchemaV1,
				"template": map[string]any{
					"scheme":                    "https",
					"discover_streams":          true,
					"event_mode":                "mqtt_push",
					"manage_camera_mqtt_config": true,
					"mqtt_broker_host":          "nats-leaf.site-alpha.test",
					"mqtt_site_id":              "site-alpha",
				},
				"inputs": []map[string]any{
					{
						"name":       "targets",
						"entity":     "devices",
						"delivery":   "paginated",
						"item_count": 2,
						"items":      []any{},
					},
				},
			})

			capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
				ConfigJSON: rawCfg,
			}, func() error {
				run_check()
				return nil
			})
			if err != nil {
				t.Fatalf("RunLocalHost: %v", err)
			}

			var result struct {
				Status  string `json:"status"`
				Summary string `json:"summary"`
				Details string `json:"details"`
			}
			_ = json.Unmarshal(capture.ResultJSON, &result)
			if result.Status != string(sdk.StatusOK) {
				t.Fatalf("status = %q, want OK even when legacy firmware lacks MQTT API (summary=%q)", result.Status, result.Summary)
			}
			if len(streamed) != 2 {
				t.Fatalf("expected both cameras to emit descriptors, got %d", len(streamed))
			}

			var details ResultDetails
			_ = json.Unmarshal([]byte(result.Details), &details)
			if details.Metadata["mqtt_unsupported"] != float64(1) {
				t.Fatalf("mqtt_unsupported = %v, want 1", details.Metadata["mqtt_unsupported"])
			}
			if details.Metadata["mqtt_active"] != float64(1) {
				t.Fatalf("mqtt_active = %v, want 1", details.Metadata["mqtt_active"])
			}
			if camNew.clientState != "active" {
				t.Fatalf("modern camera must still be reconciled alongside legacy camera; state=%q", camNew.clientState)
			}
		})
	}
}

func TestAxisMQTTPushRedactsSecretsFromErrorsAndOutputs(t *testing.T) {
	redactionProbeA := strings.Join([]string{"probe", "digest", "alpha"}, "-")
	redactionProbeB := strings.Join([]string{"probe", "broker", "beta"}, "-")
	cam := &mockMQTTCamera{
		serial:             "02005E100059",
		mac:                "02:00:5E:10:00:59",
		model:              "P3999-TEST",
		clientState:        "inactive",
		apiErrorEchoSecret: redactionProbeB + " / " + redactionProbeA,
	}

	cfg := map[string]any{
		"host":                      "192.0.2.59",
		"scheme":                    "https",
		"username":                  "synth-user",
		"event_mode":                "mqtt_push",
		"manage_camera_mqtt_config": true,
		"mqtt_broker_host":          "nats-leaf.site-alpha.test",
		"mqtt_username":             "axis-site-alpha",
	}
	cfg["pass"+"word"] = redactionProbeA
	cfg["mqtt_pass"+"word"] = redactionProbeB
	cfgJSON, _ := json.Marshal(cfg)

	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  cfgJSON,
		HTTPHandler: cam.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	rawResult := string(capture.ResultJSON)
	if strings.Contains(rawResult, redactionProbeB) || strings.Contains(rawResult, redactionProbeA) {
		t.Fatalf("result JSON leaked secret material: %s", rawResult)
	}
	if !strings.Contains(rawResult, "[REDACTED]") {
		t.Fatalf("expected redacted marker in error metadata, got: %s", rawResult)
	}
}

func managedMQTTConfig(host string) []byte {
	cfgJSON, _ := json.Marshal(map[string]any{
		"host":                      host,
		"scheme":                    "https",
		"event_mode":                "mqtt_push",
		"manage_camera_mqtt_config": true,
		"mqtt_broker_host":          "nats-leaf.site-alpha.test",
		"mqtt_site_id":              "site-alpha",
		"event_topic_filters":       "tns1:VideoSource/Motion\ntns1:Device/IO/VirtualInput",
		"mqtt_qos":                  0,
	})
	return cfgJSON
}

func runSingleMQTTCheck(t *testing.T, cam *mockMQTTCamera, cfgJSON []byte) (string, ResultDetails) {
	t.Helper()
	cam.methodsCalled = nil
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{
		ConfigJSON:  cfgJSON,
		HTTPHandler: cam.handle,
	}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	var result struct {
		Status string `json:"status"`
	}
	_ = json.Unmarshal(capture.ResultJSON, &result)
	return result.Status, decodeAxisInventoryDetails(t, capture)
}

func TestAxisMQTTEventConfigReadFailureNeverWritesEventConfig(t *testing.T) {
	cam := &mockMQTTCamera{
		serial:             "02005E100061",
		mac:                "02:00:5E:10:00:61",
		model:              "P3999-TEST",
		clientState:        "inactive",
		eventGetHTTPStatus: http.StatusInternalServerError,
	}

	_, details := runSingleMQTTCheck(t, cam, managedMQTTConfig("192.0.2.61"))

	for _, called := range cam.methodsCalled {
		if called == "event:configureEventPublication" {
			t.Fatalf("event config was written after a failed read: %v", cam.methodsCalled)
		}
	}
	warning, _ := details.Metadata["mqtt_warning"].(string)
	if !strings.Contains(warning, "HTTP 500") {
		t.Fatalf("mqtt_warning = %q, want the failed read reported", warning)
	}
}

func TestAxisMQTTEventDriftComparesEveryManagedField(t *testing.T) {
	cases := map[string]func(cam *mockMQTTCamera){
		"second filter qos":     func(cam *mockMQTTCamera) { cam.eventFilters[1].QoS = 1 },
		"filter retain":         func(cam *mockMQTTCamera) { cam.eventFilters[0].Retain = "all" },
		"include condition":     func(cam *mockMQTTCamera) { cam.eventIncludeCondition = false },
		"include serial number": func(cam *mockMQTTCamera) { cam.eventIncludeSerial = false },
	}
	for name, drift := range cases {
		t.Run(name, func(t *testing.T) {
			cam := &mockMQTTCamera{
				serial:      "02005E100062",
				mac:         "02:00:5E:10:00:62",
				model:       "P3999-TEST",
				clientState: "inactive",
			}
			cfgJSON := managedMQTTConfig("192.0.2.62")
			runSingleMQTTCheck(t, cam, cfgJSON)
			if len(cam.eventFilters) != 2 {
				t.Fatalf("reconciled filters = %+v, want 2", cam.eventFilters)
			}

			drift(cam)
			runSingleMQTTCheck(t, cam, cfgJSON)

			want := "client:getClientStatus,event:getEventPublicationConfig,event:configureEventPublication"
			if got := strings.Join(cam.methodsCalled, ","); got != want {
				t.Fatalf("methods after drift = %q, want %q", got, want)
			}
			for _, f := range cam.eventFilters {
				if f.QoS != 0 || f.Retain != "none" {
					t.Fatalf("filter %+v not restored to qos 0 / retain none", f)
				}
			}
			if !cam.eventIncludeCondition || !cam.eventIncludeSerial {
				t.Fatal("payload flags not restored")
			}
		})
	}
}

func TestAxisMQTTEmptyClientIDIsDrift(t *testing.T) {
	cam := &mockMQTTCamera{
		serial:      "02005E100063",
		mac:         "02:00:5E:10:00:63",
		model:       "P3999-TEST",
		clientState: "inactive",
	}
	cfgJSON := managedMQTTConfig("192.0.2.63")
	runSingleMQTTCheck(t, cam, cfgJSON)

	cam.clientID = ""
	runSingleMQTTCheck(t, cam, cfgJSON)

	if len(cam.methodsCalled) < 2 || cam.methodsCalled[1] != "client:configureClient" {
		t.Fatalf("methods = %v, want configureClient after clientId was cleared", cam.methodsCalled)
	}
	if cam.clientID != "axis-02005E100063" {
		t.Fatalf("clientId = %q", cam.clientID)
	}
}

func TestAxisMQTTMalformedMutationResponseIsNotReconciled(t *testing.T) {
	bodies := map[string]string{
		"html proxy page": "<html><body>502 Bad Gateway</body></html>",
		"invalid json":    "{not json",
		"missing method":  `{"apiVersion":"1.0","data":{}}`,
	}
	for name, body := range bodies {
		t.Run(name, func(t *testing.T) {
			cam := &mockMQTTCamera{
				serial:       "02005E100064",
				mac:          "02:00:5E:10:00:64",
				model:        "P3999-TEST",
				clientState:  "inactive",
				mutationBody: body,
			}
			_, details := runSingleMQTTCheck(t, cam, managedMQTTConfig("192.0.2.64"))

			if details.Metadata["mqtt_reconciled"] == true {
				t.Fatal("malformed configureClient response was accepted as reconciled")
			}
			if details.Metadata["mqtt_client_state"] == "active" {
				t.Fatal("malformed response produced an active client state")
			}
			if errMsg, _ := details.Metadata["mqtt_error"].(string); !strings.Contains(errMsg, "configureClient") {
				t.Fatalf("mqtt_error = %q, want configureClient failure", errMsg)
			}
		})
	}
}

func TestAxisMQTTActivationUnsupportedDegradesWithWarning(t *testing.T) {
	for _, statusCode := range []int{http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented} {
		t.Run(http.StatusText(statusCode), func(t *testing.T) {
			cam := &mockMQTTCamera{
				serial:             "02005E100065",
				mac:                "02:00:5E:10:00:65",
				model:              "M1065-OLD",
				clientState:        "inactive",
				activateHTTPStatus: statusCode,
			}
			status, details := runSingleMQTTCheck(t, cam, managedMQTTConfig("192.0.2.65"))

			if status != string(sdk.StatusOK) {
				t.Fatalf("status = %q, want OK", status)
			}
			if _, hasErr := details.Metadata["mqtt_error"]; hasErr {
				t.Fatalf("mqtt_error = %v, want a non-fatal warning", details.Metadata["mqtt_error"])
			}
			if details.Metadata["mqtt_api_supported"] != false {
				t.Fatalf("mqtt_api_supported = %v, want false", details.Metadata["mqtt_api_supported"])
			}
			if warning, _ := details.Metadata["mqtt_warning"].(string); !strings.Contains(warning, "activateClient") {
				t.Fatalf("mqtt_warning = %q", warning)
			}
		})
	}
}

func TestAxisMQTTActiveButDisconnectedClientIsNotHealthy(t *testing.T) {
	cam := &mockMQTTCamera{
		serial:           "02005E100066",
		mac:              "02:00:5E:10:00:66",
		model:            "Q1999-TEST",
		clientState:      "active",
		connectionStatus: "disconnected",
	}
	cfgJSON, _ := json.Marshal(map[string]any{
		"host":       "192.0.2.66",
		"scheme":     "https",
		"event_mode": "mqtt_push",
	})
	_, details := runSingleMQTTCheck(t, cam, cfgJSON)

	if details.Health["mqtt_client_active"] != 1 {
		t.Fatalf("health.mqtt_client_active = %v, want 1", details.Health["mqtt_client_active"])
	}
	if details.Health["mqtt_client_connected"] != 0 {
		t.Fatalf("health.mqtt_client_connected = %v, want 0", details.Health["mqtt_client_connected"])
	}
}

func TestAxisMQTTFleetCountsDisconnectedActiveClients(t *testing.T) {
	cams := map[string]*mockMQTTCamera{
		"192.0.2.67": {serial: "02005E100067", mac: "02:00:5E:10:00:67", model: "Q1999-TEST", clientState: "active"},
		"192.0.2.68": {serial: "02005E100068", mac: "02:00:5E:10:00:68", model: "Q1999-TEST", clientState: "active", connectionStatus: "disconnected"},
	}
	router := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		parsed, _ := url.Parse(req.URL)
		return cams[parsed.Hostname()].handle(ctx, req)
	}
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler([]map[string]any{
			{"uid": "sr:cam-67", "ip": "192.0.2.67"},
			{"uid": "sr:cam-68", "ip": "192.0.2.68"},
		}),
		httpRequestBatch:   batchHTTPHandlerFromSingle(router, nil),
		emitInventoryBatch: func([]byte) int32 { return hostErrCodeOK },
	})
	rawCfg, _ := json.Marshal(map[string]any{
		"schema":   sdk.PluginInputsSchemaV1,
		"template": map[string]any{"scheme": "https", "event_mode": "mqtt_push"},
		"inputs": []map[string]any{
			{"name": "targets", "entity": "devices", "delivery": "paginated", "item_count": 2, "items": []any{}},
		},
	})
	capture, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: rawCfg}, func() error {
		run_check()
		return nil
	})
	if err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}
	details := decodeAxisInventoryDetails(t, capture)
	for key, want := range map[string]float64{"mqtt_active": 2, "mqtt_connected": 1, "mqtt_disconnected": 1} {
		if details.Metadata[key] != want {
			t.Fatalf("%s = %v, want %v", key, details.Metadata[key], want)
		}
	}
}

func TestAxisEventModeDescriptorMetadataAcrossModes(t *testing.T) {
	wsDescriptors := []CameraDescriptor{{CameraID: "02005E100070"}}
	attachMQTTDescriptorMetadata(wsDescriptors, axisEventModePullWebSocket, true, axisMQTTStatus{State: "active", ConnectionStatus: "connected"})
	if wsDescriptors[0].Metadata["event_mode"] != axisEventModePullWebSocket {
		t.Fatalf("event_mode = %v, want %q", wsDescriptors[0].Metadata["event_mode"], axisEventModePullWebSocket)
	}
	if _, exists := wsDescriptors[0].Metadata["mqtt_connection_status"]; exists {
		t.Fatalf("pull_websocket descriptor must not carry mqtt_connection_status")
	}

	disabledDescriptors := []CameraDescriptor{{CameraID: "02005E100071"}}
	attachMQTTDescriptorMetadata(disabledDescriptors, axisEventModeDisabled, true, axisMQTTStatus{})
	if disabledDescriptors[0].Metadata["event_mode"] != axisEventModeDisabled {
		t.Fatalf("event_mode = %v, want %q", disabledDescriptors[0].Metadata["event_mode"], axisEventModeDisabled)
	}

	wsOffDescriptors := []CameraDescriptor{{CameraID: "02005E100072"}}
	attachMQTTDescriptorMetadata(wsOffDescriptors, axisEventModePullWebSocket, false, axisMQTTStatus{})
	if wsOffDescriptors[0].Metadata["event_mode"] != axisEventModeDisabled {
		t.Fatalf("pull_websocket with collect_events=false: event_mode = %v, want %q", wsOffDescriptors[0].Metadata["event_mode"], axisEventModeDisabled)
	}
}

func TestAxisMQTTSingleWithoutIdentityOnlyReadsClientStatus(t *testing.T) {
	cam := &mockMQTTCamera{model: "P3999-TEST", clientState: "inactive"}

	_, details := runSingleMQTTCheck(t, cam, managedMQTTConfig("cam01.example.com"))

	if got := strings.Join(cam.methodsCalled, ","); got != "client:getClientStatus" {
		t.Fatalf("methods = %q, want only the read-only status check", got)
	}
	if cam.clientState != "inactive" {
		t.Fatalf("clientState = %q, a camera without identity must not be activated", cam.clientState)
	}
	if warning, _ := details.Metadata["mqtt_warning"].(string); warning != axisMQTTMissingIdentityWarning {
		t.Fatalf("mqtt_warning = %q", warning)
	}
}

func TestAxisMQTTFleetWithoutIdentityOnlyReadsClientStatus(t *testing.T) {
	noIdentity := &mockMQTTCamera{model: "Q1999-TEST", clientState: "inactive"}
	identified := &mockMQTTCamera{serial: "02005E100071", mac: "02:00:5E:10:00:71", model: "Q1999-TEST", clientState: "inactive"}
	cams := map[string]*mockMQTTCamera{"cam01.example.com": noIdentity, "192.0.2.71": identified}
	router := func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		parsed, _ := url.Parse(req.URL)
		return cams[parsed.Hostname()].handle(ctx, req)
	}
	installNativeHostABI(t, &nativeHostABIHooks{
		getTargetPage: paginatedTargetPageHandler([]map[string]any{
			{"uid": "sr:cam-70", "ip": "cam01.example.com"},
			{"uid": "sr:cam-71", "ip": "192.0.2.71"},
		}),
		httpRequestBatch:   batchHTTPHandlerFromSingle(router, nil),
		emitInventoryBatch: func([]byte) int32 { return hostErrCodeOK },
	})
	rawCfg, _ := json.Marshal(map[string]any{
		"schema": sdk.PluginInputsSchemaV1,
		"template": map[string]any{
			"scheme":                    "https",
			"event_mode":                "mqtt_push",
			"manage_camera_mqtt_config": true,
			"mqtt_broker_host":          "nats-leaf.site-alpha.test",
			"mqtt_site_id":              "site-alpha",
		},
		"inputs": []map[string]any{
			{"name": "targets", "entity": "devices", "delivery": "paginated", "item_count": 2, "items": []any{}},
		},
	})
	if _, err := sdk.RunLocalHost(sdk.LocalHostOptions{ConfigJSON: rawCfg}, func() error {
		run_check()
		return nil
	}); err != nil {
		t.Fatalf("RunLocalHost: %v", err)
	}

	if got := strings.Join(noIdentity.methodsCalled, ","); got != "client:getClientStatus" {
		t.Fatalf("camera without identity methods = %q, want only the read-only status check", got)
	}
	if noIdentity.clientState != "inactive" {
		t.Fatalf("camera without identity was activated")
	}
	if identified.clientState != "active" || identified.eventCustomTopicPrefix != "mqtt/events/axis/site-alpha/02005E100071" {
		t.Fatalf("identified camera not reconciled: state=%q prefix=%q methods=%v",
			identified.clientState, identified.eventCustomTopicPrefix, identified.methodsCalled)
	}
}
