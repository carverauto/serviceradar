package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const (
	axisEventModePullWebSocket   = "pull_websocket"
	axisEventModeListenWebSocket = "listen_websocket"
	axisEventModeMQTTPush        = "mqtt_push"
	axisEventModeDisabled        = "disabled"

	axisMQTTClientPath = "/axis-cgi/mqtt/client.cgi"
	axisMQTTEventPath  = "/axis-cgi/mqtt/event.cgi"

	defaultAxisMQTTTLSPort       = 8883
	defaultAxisMQTTPlaintextPort = 1883
	defaultAxisMQTTTopicPrefix   = "mqtt/events/axis"
	defaultAxisMQTTSiteID        = "default"

	mqttEventRetainNone = "none"
)

var (
	mqttGetClientStatusBody = []byte(`{"apiVersion":"1.0","method":"getClientStatus"}`)
	mqttActivateClientBody  = []byte(`{"apiVersion":"1.0","method":"activateClient"}`)
	mqttGetEventConfigBody  = []byte(`{"apiVersion":"1.0","method":"getEventPublicationConfig"}`)
)

// axisMQTTStatus summarizes the observed/reconciled MQTT state for one camera.
// Never holds secrets or raw payloads.
type axisMQTTStatus struct {
	Supported        bool
	Unsupported      bool
	State            string
	ConnectionStatus string
	Reconciled       bool
	EventReconciled  bool
	Warning          string
	Error            string
}

type mqttClientStatusData struct {
	State              string
	ConnectionStatus   string
	ServerProtocol     string
	ServerHost         string
	ServerPort         int
	Username           string
	ClientID           string
	ValidateServerCert *bool
}

type mqttEventFilter struct {
	TopicFilter string
	QoS         int
	Retain      string
}

type mqttEventPublicationConfig struct {
	TopicPrefix                  string
	CustomTopicPrefix            string
	AppendEventTopic             *bool
	IncludeConditionName         *bool
	IncludeSerialNumberInPayload *bool
	Filters                      []mqttEventFilter
}

func effectiveEventMode(cfg Config) string {
	switch strings.ToLower(strings.TrimSpace(cfg.EventMode)) {
	case "", axisEventModePullWebSocket:
		return axisEventModePullWebSocket
	case axisEventModeListenWebSocket:
		return axisEventModeListenWebSocket
	case axisEventModeMQTTPush:
		return axisEventModeMQTTPush
	case axisEventModeDisabled:
		return axisEventModeDisabled
	default:
		sdk.Log.Warn("unknown event_mode configured; defaulting to disabled")
		return axisEventModeDisabled
	}
}

func effectiveMQTTUseTLS(cfg Config) bool {
	if cfg.MQTTUseTLS == nil {
		return true
	}
	return *cfg.MQTTUseTLS
}

func effectiveMQTTValidateServerCert(cfg Config) bool {
	if cfg.MQTTValidateServerCert == nil {
		return true
	}
	return *cfg.MQTTValidateServerCert
}

func effectiveMQTTPort(cfg Config) int {
	if cfg.MQTTBrokerPort > 0 {
		return cfg.MQTTBrokerPort
	}
	if effectiveMQTTUseTLS(cfg) {
		return defaultAxisMQTTTLSPort
	}
	return defaultAxisMQTTPlaintextPort
}

func effectiveMQTTProtocol(cfg Config) string {
	if effectiveMQTTUseTLS(cfg) {
		return "ssl"
	}
	return "tcp"
}

func effectiveMQTTQoS(cfg Config) int {
	if cfg.MQTTQoS == 1 {
		return 1
	}
	return 0
}

const axisMQTTMissingIdentityWarning = "camera has no serial, MAC or IP identity; MQTT configuration skipped"

func effectiveMQTTTopicPrefix(cfg Config, cameraID string) string {
	site := sanitizeMQTTSegment(cfg.MQTTSiteID)
	if site == "" {
		site = defaultAxisMQTTSiteID
	}
	return defaultAxisMQTTTopicPrefix + "/" + site + "/" + sanitizeMQTTSegment(cameraID)
}

func effectiveMQTTClientID(cameraID string) string {
	return "axis-" + sanitizeMQTTSegment(cameraID)
}

func sanitizeMQTTSegment(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(len(raw))
	for i := 0; i < len(raw); i++ {
		ch := raw[i]
		switch {
		case (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_':
			b.WriteByte(ch)
		case ch == ':' || ch == '.' || ch == '/' || ch == ' ':
			b.WriteByte('-')
		}
	}
	return strings.Trim(b.String(), "-")
}

func isMQTTUnsupportedStatus(status int) bool {
	return status == http.StatusNotFound ||
		status == http.StatusMethodNotAllowed ||
		status == http.StatusNotImplemented
}

// sanitizeAxisSecretText strips configured credentials from any diagnostic
// message before it can reach logs, result summaries, or metadata.
func sanitizeAxisSecretText(raw string, secrets ...string) string {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" {
		return ""
	}
	for _, secret := range secrets {
		if secret != "" && strings.Contains(cleaned, secret) {
			cleaned = strings.ReplaceAll(cleaned, secret, "[REDACTED]")
		}
	}
	return cleaned
}

func parseMQTTClientStatusJSON(body string) (mqttClientStatusData, string, bool) {
	trimmed := strings.TrimSpace(body)
	if !strings.HasPrefix(trimmed, "{") {
		return mqttClientStatusData{}, "", false
	}

	var envelope struct {
		Error *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
		Data *struct {
			Status *struct {
				State            string `json:"state"`
				ConnectionStatus string `json:"connectionStatus"`
			} `json:"status"`
			Config *struct {
				Server *struct {
					Protocol string `json:"protocol"`
					Host     string `json:"host"`
					Port     int    `json:"port"`
				} `json:"server"`
				Username string `json:"username"`
				ClientID string `json:"clientId"`
				SSL      *struct {
					ValidateServerCert *bool `json:"validateServerCert"`
				} `json:"ssl"`
			} `json:"config"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(trimmed), &envelope); err != nil {
		return mqttClientStatusData{}, "", false
	}
	if envelope.Error != nil {
		return mqttClientStatusData{}, fmt.Sprintf("vapix mqtt error %d: %s", envelope.Error.Code, strings.TrimSpace(envelope.Error.Message)), false
	}
	if envelope.Data == nil {
		return mqttClientStatusData{}, "", false
	}

	var out mqttClientStatusData
	if envelope.Data.Status != nil {
		out.State = strings.ToLower(strings.TrimSpace(envelope.Data.Status.State))
		out.ConnectionStatus = strings.ToLower(strings.TrimSpace(envelope.Data.Status.ConnectionStatus))
	}
	if envelope.Data.Config != nil {
		out.Username = strings.TrimSpace(envelope.Data.Config.Username)
		out.ClientID = strings.TrimSpace(envelope.Data.Config.ClientID)
		if envelope.Data.Config.Server != nil {
			out.ServerProtocol = strings.ToLower(strings.TrimSpace(envelope.Data.Config.Server.Protocol))
			out.ServerHost = strings.TrimSpace(envelope.Data.Config.Server.Host)
			out.ServerPort = envelope.Data.Config.Server.Port
		}
		if envelope.Data.Config.SSL != nil {
			out.ValidateServerCert = envelope.Data.Config.SSL.ValidateServerCert
		}
	}
	return out, "", true
}

func parseMQTTEventConfigJSON(body string) (mqttEventPublicationConfig, string, bool) {
	trimmed := strings.TrimSpace(body)
	if !strings.HasPrefix(trimmed, "{") {
		return mqttEventPublicationConfig{}, "", false
	}

	var envelope struct {
		Error *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
		Data *struct {
			EventPublicationConfig *struct {
				TopicPrefix                  string `json:"topicPrefix"`
				CustomTopicPrefix            string `json:"customTopicPrefix"`
				AppendEventTopic             *bool  `json:"appendEventTopic"`
				IncludeConditionName         *bool  `json:"includeConditionName"`
				IncludeSerialNumberInPayload *bool  `json:"includeSerialNumberInPayload"`
				EventFilterList              []struct {
					TopicFilter string `json:"topicFilter"`
					QoS         int    `json:"qos"`
					Retain      string `json:"retain"`
				} `json:"eventFilterList"`
			} `json:"eventPublicationConfig"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(trimmed), &envelope); err != nil {
		return mqttEventPublicationConfig{}, "", false
	}
	if envelope.Error != nil {
		return mqttEventPublicationConfig{}, fmt.Sprintf("vapix mqtt event error %d: %s", envelope.Error.Code, strings.TrimSpace(envelope.Error.Message)), false
	}
	if envelope.Data == nil || envelope.Data.EventPublicationConfig == nil {
		return mqttEventPublicationConfig{}, "", false
	}

	cfgData := envelope.Data.EventPublicationConfig
	out := mqttEventPublicationConfig{
		TopicPrefix:                  strings.TrimSpace(cfgData.TopicPrefix),
		CustomTopicPrefix:            strings.Trim(strings.TrimSpace(cfgData.CustomTopicPrefix), "/"),
		AppendEventTopic:             cfgData.AppendEventTopic,
		IncludeConditionName:         cfgData.IncludeConditionName,
		IncludeSerialNumberInPayload: cfgData.IncludeSerialNumberInPayload,
		Filters:                      make([]mqttEventFilter, 0, len(cfgData.EventFilterList)),
	}
	for _, item := range cfgData.EventFilterList {
		out.Filters = append(out.Filters, mqttEventFilter{
			TopicFilter: strings.TrimSpace(item.TopicFilter),
			QoS:         item.QoS,
			Retain:      strings.ToLower(strings.TrimSpace(item.Retain)),
		})
	}
	return out, "", true
}

// vapixMutationError validates the JSON-RPC envelope of a successful (HTTP 200)
// VAPIX mutation response. It returns "" only when the body is a JSON object
// that echoes the expected method and carries no error object.
func vapixMutationError(body, method string) string {
	trimmed := strings.TrimSpace(body)
	var env struct {
		Method string `json:"method"`
		Error  *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if !strings.HasPrefix(trimmed, "{") || json.Unmarshal([]byte(trimmed), &env) != nil {
		return "unreadable " + method + " response"
	}
	if env.Error != nil {
		return fmt.Sprintf("vapix mqtt error %d: %s", env.Error.Code, strings.TrimSpace(env.Error.Message))
	}
	if env.Method != method {
		return "unexpected " + method + " response"
	}
	return ""
}

// mqttEventConfigReadError reports why a getEventPublicationConfig response
// cannot establish drift, or "" with the parsed config when it can. A failed
// read never triggers a write.
func mqttEventConfigReadError(status int, body string) (mqttEventPublicationConfig, string) {
	if status != http.StatusOK {
		return mqttEventPublicationConfig{}, fmt.Sprintf("mqtt event config check failed: HTTP %d", status)
	}
	current, apiErr, ok := parseMQTTEventConfigJSON(body)
	if ok {
		return current, ""
	}
	if apiErr != "" {
		return mqttEventPublicationConfig{}, "mqtt event config check failed: " + apiErr
	}
	return mqttEventPublicationConfig{}, "mqtt event config check failed: unreadable response"
}

func needsMQTTClientConfigure(current mqttClientStatusData, cfg Config, cameraID string) bool {
	desiredHost := strings.TrimSpace(cfg.MQTTBrokerHost)
	desiredPort := effectiveMQTTPort(cfg)
	desiredProtocol := effectiveMQTTProtocol(cfg)
	desiredUser := strings.TrimSpace(cfg.MQTTUsername)
	desiredClientID := effectiveMQTTClientID(cameraID)

	if !strings.EqualFold(current.ServerHost, desiredHost) ||
		current.ServerPort != desiredPort ||
		!strings.EqualFold(current.ServerProtocol, desiredProtocol) {
		return true
	}
	if desiredUser != "" && current.Username != desiredUser {
		return true
	}
	if current.ClientID != desiredClientID {
		return true
	}
	if effectiveMQTTUseTLS(cfg) && current.ValidateServerCert != nil && *current.ValidateServerCert != effectiveMQTTValidateServerCert(cfg) {
		return true
	}
	return false
}

func buildMQTTConfigureClientBody(cfg Config, cameraID string) ([]byte, error) {
	params := map[string]any{
		"server": map[string]any{
			"protocol": effectiveMQTTProtocol(cfg),
			"host":     strings.TrimSpace(cfg.MQTTBrokerHost),
			"port":     effectiveMQTTPort(cfg),
		},
		"clientId": effectiveMQTTClientID(cameraID),
	}
	if username := strings.TrimSpace(cfg.MQTTUsername); username != "" {
		params["username"] = username
	}
	if cfg.MQTTPassword != "" {
		params["password"] = cfg.MQTTPassword
	}
	if effectiveMQTTUseTLS(cfg) {
		params["ssl"] = map[string]any{
			"validateServerCert": effectiveMQTTValidateServerCert(cfg),
		}
	}
	return json.Marshal(map[string]any{
		"apiVersion": "1.0",
		"method":     "configureClient",
		"params":     params,
	})
}

func desiredMQTTEventFilters(cfg Config) []string {
	filters := parseAxisTopicFilters(cfg.EventTopicFilters)
	if len(filters) == 0 {
		return []string{""}
	}
	return filters
}

func needsMQTTEventConfigure(current mqttEventPublicationConfig, cfg Config, cameraID string) bool {
	desiredPrefix := effectiveMQTTTopicPrefix(cfg, cameraID)
	if !strings.EqualFold(current.TopicPrefix, "custom") || current.CustomTopicPrefix != desiredPrefix {
		return true
	}
	for _, flag := range []*bool{current.AppendEventTopic, current.IncludeConditionName, current.IncludeSerialNumberInPayload} {
		if flag != nil && !*flag {
			return true
		}
	}
	desiredFilters := desiredMQTTEventFilters(cfg)
	if len(current.Filters) != len(desiredFilters) {
		return true
	}
	desiredQoS := effectiveMQTTQoS(cfg)
	for i := range desiredFilters {
		got := current.Filters[i]
		if got.TopicFilter != desiredFilters[i] || got.QoS != desiredQoS || (got.Retain != "" && got.Retain != mqttEventRetainNone) {
			return true
		}
	}
	return false
}

func buildMQTTConfigureEventBody(cfg Config, cameraID string) ([]byte, error) {
	filters := desiredMQTTEventFilters(cfg)
	qos := effectiveMQTTQoS(cfg)
	filterList := make([]map[string]any, 0, len(filters))
	for _, filter := range filters {
		filterList = append(filterList, map[string]any{
			"topicFilter": filter,
			"qos":         qos,
			"retain":      mqttEventRetainNone,
		})
	}
	return json.Marshal(map[string]any{
		"apiVersion": "1.0",
		"method":     "configureEventPublication",
		"params": map[string]any{
			"topicPrefix":                  "custom",
			"customTopicPrefix":            effectiveMQTTTopicPrefix(cfg, cameraID),
			"appendEventTopic":             true,
			"includeConditionName":         true,
			"includeSerialNumberInPayload": true,
			"eventFilterList":              filterList,
		},
	})
}

// reconcileAxisMQTTSingle executes MQTT status inspection and optional
// declarative VAPIX MQTT client/event provisioning for a single camera.
func reconcileAxisMQTTSingle(
	ctx context.Context,
	client cameraHTTPGetter,
	cfg Config,
	cameraID string,
) (axisMQTTStatus, []EndpointResult) {
	var status axisMQTTStatus
	var endpoints []EndpointResult

	if cfg.ManageCameraMQTTConfig && strings.TrimSpace(cfg.MQTTBrokerHost) == "" {
		status.Warning = "mqtt_broker_host is required when manage_camera_mqtt_config is enabled"
		return status, nil
	}

	statusRes, supported := postJSONEndpoint(ctx, client, axisMQTTClientPath, mqttGetClientStatusBody)
	if !supported {
		status.Unsupported = true
		status.State = "unsupported"
		status.Warning = "camera HTTP client does not support JSON-RPC MQTT API"
		return status, nil
	}

	if statusRes.Error != "" {
		status.Error = sanitizeAxisSecretText(statusRes.Error, cfg.Password, cfg.MQTTPassword)
		statusRes.Error = status.Error
		statusRes.Body = ""
		endpoints = append(endpoints, statusRes)
		return status, endpoints
	}
	if isMQTTUnsupportedStatus(statusRes.Status) {
		status.Unsupported = true
		status.State = "unsupported"
		status.Warning = fmt.Sprintf("camera firmware does not support %s (HTTP %d)", axisMQTTClientPath, statusRes.Status)
		return status, nil
	}
	if statusRes.Status != http.StatusOK {
		status.Error = fmt.Sprintf("%s: HTTP %d", axisMQTTClientPath, statusRes.Status)
		statusRes.Body = ""
		endpoints = append(endpoints, statusRes)
		return status, endpoints
	}

	parsed, apiErr, ok := parseMQTTClientStatusJSON(statusRes.Body)
	statusRes.Body = ""
	if !ok {
		if apiErr != "" {
			status.Error = sanitizeAxisSecretText(apiErr, cfg.Password, cfg.MQTTPassword)
		} else {
			status.Error = "unreadable MQTT client status response"
		}
		statusRes.Error = status.Error
		endpoints = append(endpoints, statusRes)
		return status, endpoints
	}

	status.Supported = true
	status.State = parsed.State
	if status.State == "" {
		status.State = "unknown"
	}
	status.ConnectionStatus = parsed.ConnectionStatus
	endpoints = append(endpoints, statusRes)

	if !cfg.ManageCameraMQTTConfig {
		return status, endpoints
	}
	if sanitizeMQTTSegment(cameraID) == "" {
		status.Warning = axisMQTTMissingIdentityWarning
		return status, endpoints
	}

	configUpdated := false
	if needsMQTTClientConfigure(parsed, cfg, cameraID) {
		body, err := buildMQTTConfigureClientBody(cfg, cameraID)
		if err != nil {
			status.Error = "failed to build MQTT configureClient request"
			return status, endpoints
		}
		cfgRes, _ := postJSONEndpoint(ctx, client, axisMQTTClientPath, body)
		cfgRes.Error = sanitizeAxisSecretText(cfgRes.Error, cfg.Password, cfg.MQTTPassword)
		if cfgRes.Error == "" && isMQTTUnsupportedStatus(cfgRes.Status) {
			status.Unsupported = true
			status.State = "unsupported"
			status.Warning = fmt.Sprintf("camera firmware does not support MQTT configureClient (HTTP %d)", cfgRes.Status)
			return status, endpoints
		}
		if cfgRes.Error == "" && cfgRes.Status == http.StatusOK {
			if errMsg := vapixMutationError(cfgRes.Body, "configureClient"); errMsg != "" {
				cfgRes.Error = sanitizeAxisSecretText(errMsg, cfg.Password, cfg.MQTTPassword)
			}
		} else if cfgRes.Error == "" && cfgRes.Status != http.StatusOK {
			cfgRes.Error = fmt.Sprintf("configureClient: HTTP %d", cfgRes.Status)
		}
		cfgRes.Body = ""
		endpoints = append(endpoints, cfgRes)
		if cfgRes.Error != "" {
			status.Error = cfgRes.Error
			return status, endpoints
		}
		configUpdated = true
		status.Reconciled = true
	}

	if configUpdated || status.State != "active" {
		actRes, _ := postJSONEndpoint(ctx, client, axisMQTTClientPath, mqttActivateClientBody)
		actRes.Error = sanitizeAxisSecretText(actRes.Error, cfg.Password, cfg.MQTTPassword)
		if actRes.Error == "" && isMQTTUnsupportedStatus(actRes.Status) {
			status.Unsupported = true
			status.State = "unsupported"
			status.Warning = fmt.Sprintf("camera firmware does not support MQTT activateClient (HTTP %d)", actRes.Status)
			return status, endpoints
		}
		if actRes.Error == "" && actRes.Status == http.StatusOK {
			if errMsg := vapixMutationError(actRes.Body, "activateClient"); errMsg != "" {
				actRes.Error = sanitizeAxisSecretText(errMsg, cfg.Password, cfg.MQTTPassword)
			} else {
				status.State = "active"
				status.Reconciled = true
			}
		} else if actRes.Error == "" && actRes.Status != http.StatusOK {
			actRes.Error = fmt.Sprintf("activateClient: HTTP %d", actRes.Status)
		}
		actRes.Body = ""
		endpoints = append(endpoints, actRes)
		if actRes.Error != "" {
			status.Error = actRes.Error
			return status, endpoints
		}
	}

	// Reconcile MQTT event publication config (/axis-cgi/mqtt/event.cgi).
	evtGetRes, _ := postJSONEndpoint(ctx, client, axisMQTTEventPath, mqttGetEventConfigBody)
	evtGetRes.Error = sanitizeAxisSecretText(evtGetRes.Error, cfg.Password, cfg.MQTTPassword)
	if evtGetRes.Error != "" {
		status.Warning = "mqtt event config check failed: " + evtGetRes.Error
		return status, endpoints
	}
	if isMQTTUnsupportedStatus(evtGetRes.Status) {
		status.Warning = fmt.Sprintf("camera firmware does not support %s (HTTP %d)", axisMQTTEventPath, evtGetRes.Status)
		return status, endpoints
	}

	curEvt, readErr := mqttEventConfigReadError(evtGetRes.Status, evtGetRes.Body)
	evtGetRes.Body = ""
	endpoints = append(endpoints, evtGetRes)
	if readErr != "" {
		status.Warning = sanitizeAxisSecretText(readErr, cfg.Password, cfg.MQTTPassword)
		return status, endpoints
	}

	if needsMQTTEventConfigure(curEvt, cfg, cameraID) {
		evtBody, err := buildMQTTConfigureEventBody(cfg, cameraID)
		if err != nil {
			status.Error = "failed to build MQTT configureEventPublication request"
			return status, endpoints
		}
		evtSetRes, _ := postJSONEndpoint(ctx, client, axisMQTTEventPath, evtBody)
		evtSetRes.Error = sanitizeAxisSecretText(evtSetRes.Error, cfg.Password, cfg.MQTTPassword)
		if evtSetRes.Error == "" && isMQTTUnsupportedStatus(evtSetRes.Status) {
			status.Warning = fmt.Sprintf("camera firmware does not support MQTT event publication (HTTP %d)", evtSetRes.Status)
			return status, endpoints
		}
		if evtSetRes.Error == "" && evtSetRes.Status == http.StatusOK {
			if errMsg := vapixMutationError(evtSetRes.Body, "configureEventPublication"); errMsg != "" {
				evtSetRes.Error = sanitizeAxisSecretText(errMsg, cfg.Password, cfg.MQTTPassword)
			} else {
				status.EventReconciled = true
			}
		} else if evtSetRes.Error == "" && evtSetRes.Status != http.StatusOK {
			evtSetRes.Error = fmt.Sprintf("configureEventPublication: HTTP %d", evtSetRes.Status)
		}
		evtSetRes.Body = ""
		endpoints = append(endpoints, evtSetRes)
		if evtSetRes.Error != "" {
			status.Error = evtSetRes.Error
		}
	}

	return status, endpoints
}

// addMQTTHealthMetrics reports client activation and broker connection as
// separate signals: an active client can still be disconnected from its broker.
func addMQTTHealthMetrics(metrics map[string]metricPoint, eventMode string, status axisMQTTStatus) {
	if eventMode != axisEventModeMQTTPush || !status.Supported {
		return
	}
	metrics["mqtt_client_active"] = metricPoint{Value: boolMetricValue(status.State == "active"), Unit: "state"}
	metrics["mqtt_client_connected"] = metricPoint{Value: boolMetricValue(status.mqttConnected()), Unit: "state"}
}

func (s axisMQTTStatus) mqttConnected() bool {
	return s.ConnectionStatus == "connected"
}

func boolMetricValue(v bool) float64 {
	if v {
		return 1
	}
	return 0
}

func attachMQTTDescriptorMetadata(descriptors []CameraDescriptor, eventMode string, collectEvents bool, mqttStatus axisMQTTStatus) {
	if eventMode == "" {
		return
	}
	if (eventMode == axisEventModePullWebSocket || eventMode == axisEventModeListenWebSocket) && !collectEvents {
		eventMode = axisEventModeDisabled
	}
	for i := range descriptors {
		if descriptors[i].Metadata == nil {
			descriptors[i].Metadata = map[string]interface{}{}
		}
		descriptors[i].Metadata["event_mode"] = eventMode
		if eventMode != axisEventModeMQTTPush {
			continue
		}
		if mqttStatus.State != "" {
			descriptors[i].Metadata["mqtt_client_state"] = mqttStatus.State
		}
		if mqttStatus.ConnectionStatus != "" {
			descriptors[i].Metadata["mqtt_connection_status"] = mqttStatus.ConnectionStatus
		}
		if mqttStatus.Unsupported {
			descriptors[i].Metadata["mqtt_api_supported"] = false
		} else if mqttStatus.Supported {
			descriptors[i].Metadata["mqtt_api_supported"] = true
		}
		if mqttStatus.Reconciled || mqttStatus.EventReconciled {
			descriptors[i].Metadata["mqtt_reconciled"] = true
		}
		if mqttStatus.Warning != "" {
			descriptors[i].Metadata["mqtt_warning"] = mqttStatus.Warning
		}
	}
}
