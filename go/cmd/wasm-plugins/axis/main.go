package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"

	"github.com/carverauto/serviceradar/contrib/plugins/go/axis/internal/axisref"
)

type Config struct {
	sdk.CameraPluginConfig
	CredentialRuleID  string `json:"credential_rule_id"`
	EventTopicFilters string `json:"event_topic_filters"`
	PasswordSecretRef string `json:"password_secret_ref"`
	StreamAuthMode    string `json:"stream_auth_mode"`
	HTTPPort          int    `json:"http_port"`
	RTSPPort          int    `json:"rtsp_port"`
	// TimeoutMS is the canonical request timeout in milliseconds emitted by the
	// credential materializer (params_template). It takes precedence over the
	// legacy string Timeout when set. See config_envelope.go normalizeTimeout.
	TimeoutMS int `json:"timeout_ms"`

	// EventMode selects camera event collection: pull_websocket (default),
	// mqtt_push, or disabled.
	EventMode string `json:"event_mode"`

	// Opt-in declarative VAPIX MQTT client provisioning (only active when
	// EventMode == "mqtt_push").
	ManageCameraMQTTConfig bool   `json:"manage_camera_mqtt_config"`
	MQTTBrokerHost         string `json:"mqtt_broker_host"`
	MQTTBrokerPort         int    `json:"mqtt_broker_port"`
	MQTTUseTLS             *bool  `json:"mqtt_use_tls"`
	MQTTUsername           string `json:"mqtt_username"`
	MQTTPassword           string `json:"mqtt_password"`
	MQTTPasswordSecretRef  string `json:"mqtt_password_secret_ref"`
	MQTTSiteID             string `json:"mqtt_site_id"`
	MQTTQoS                int    `json:"mqtt_qos"`
	MQTTValidateServerCert *bool  `json:"mqtt_validate_server_cert"`

	// Fleet batching controls (bounded by host runtime limits).
	BatchSize            int `json:"batch_size"`
	HTTPBatchConcurrency int `json:"http_batch_concurrency"`

	// RuleBindings maps credential_rule_id -> per-rule config overlay in
	// consolidated multi-rule serviceradar.plugin_inputs.v1 envelopes.
	RuleBindings map[string]json.RawMessage `json:"rule_bindings,omitempty"`
}

type EndpointResult struct {
	Path       string        `json:"path"`
	Status     int           `json:"status"`
	DurationMS int64         `json:"duration_ms"`
	BodyBytes  int           `json:"body_bytes"`
	Error      string        `json:"error,omitempty"`
	KVCount    int           `json:"kv_count,omitempty"`
	KVSample   []string      `json:"kv_sample,omitempty"`
	EventCount int           `json:"event_count,omitempty"`
	Body       string        `json:"body,omitempty"`
	Duration   time.Duration `json:"-"`
}

type StreamInfo struct {
	ID                    string `json:"id"`
	Protocol              string `json:"protocol"`
	URL                   string `json:"url,omitempty"`
	SourceOrigin          string `json:"source_origin,omitempty"`
	AuthMode              string `json:"auth_mode"`
	CredentialReferenceID string `json:"credential_reference_id,omitempty"`
	Source                string `json:"source"`
}

type CameraDescriptor struct {
	DeviceUID          string                 `json:"device_uid"`
	Vendor             string                 `json:"vendor"`
	CameraID           string                 `json:"camera_id"`
	DisplayName        string                 `json:"display_name,omitempty"`
	SourceURL          string                 `json:"source_url,omitempty"`
	SourceOrigin       string                 `json:"source_origin,omitempty"`
	StreamProfiles     []CameraStreamProfile  `json:"stream_profiles,omitempty"`
	Metadata           map[string]interface{} `json:"metadata,omitempty"`
	AvailabilityStatus string                 `json:"availability_status,omitempty"`
	PTZ                *CameraPTZ             `json:"ptz,omitempty"`
	SensorKind         string                 `json:"sensor_kind,omitempty"`
}

type CameraStreamProfile struct {
	ProfileName       string                 `json:"profile_name"`
	VendorProfileID   string                 `json:"vendor_profile_id,omitempty"`
	SourceURLOverride string                 `json:"source_url_override,omitempty"`
	SourceOrigin      string                 `json:"source_origin,omitempty"`
	RTSPTransport     string                 `json:"rtsp_transport,omitempty"`
	CodecHint         string                 `json:"codec_hint,omitempty"`
	Metadata          map[string]interface{} `json:"metadata,omitempty"`
}

type ResultDetails struct {
	CameraHost        string                 `json:"camera_host,omitempty"`
	DeviceInfo        map[string]string      `json:"device_info,omitempty"`
	DiscoveredAPIs    map[string]any         `json:"discovered_apis,omitempty"`
	Streams           []StreamInfo           `json:"streams,omitempty"`
	CameraDescriptors []CameraDescriptor     `json:"camera_descriptors,omitempty"`
	StreamAuthMode    string                 `json:"stream_auth_mode,omitempty"`
	CredentialRefID   string                 `json:"credential_reference_id,omitempty"`
	Health            map[string]float64     `json:"health,omitempty"`
	Endpoints         []EndpointResult       `json:"endpoints,omitempty"`
	CollectionError   string                 `json:"collection_error,omitempty"`
	InventoryComplete bool                   `json:"inventory_complete,omitempty"`
	Enrichment        map[string]any         `json:"device_enrichment,omitempty"`
	Metadata          map[string]interface{} `json:"metadata,omitempty"`
	PTZ               *CameraPTZ             `json:"-"`
}

type metricPoint struct {
	Value float64
	Unit  string
}

type cameraHTTPGetter interface {
	GetContext(context.Context, string) (*sdk.HTTPResponse, error)
}

type axisEventWebSocket interface {
	Send([]byte, time.Duration) error
	Recv([]byte, time.Duration) (int, error)
	Close() error
}

var axisEventWebSocketConnect = func(rawURL string, headers map[string]string, timeout time.Duration, insecureSkipVerify bool) (axisEventWebSocket, error) {
	return webSocketConnect(rawURL, headers, timeout, insecureSkipVerify)
}

func getEndpoint(ctx context.Context, client cameraHTTPGetter, path string) EndpointResult {
	resp, err := client.GetContext(ctx, path)
	if err != nil {
		return EndpointResult{Path: path, Error: err.Error()}
	}

	return EndpointResult{
		Path:       path,
		Status:     resp.Status,
		DurationMS: resp.Duration.Milliseconds(),
		BodyBytes:  len(resp.Body),
		Body:       string(resp.Body),
		Duration:   resp.Duration,
	}
}

//export run_check
func run_check() {
	raw, rawErr := loadRawConfigBytes()
	if handleAxisSourceResolution(raw) || handleAxisSnapshot(raw) {
		return
	}

	_ = sdk.Execute(func() (*sdk.Result, error) {
		// TinyGo reflection metadata retention workaround.
		var initCfg Config
		_ = json.Unmarshal([]byte(`{"host":"x"}`), &initCfg)

		cfg := defaultConfig()
		var batch axisTargetBatch
		err := rawErr
		if err == nil {
			cfg, batch, err = decodeTargets(raw)
		}
		if err != nil {
			sdk.Log.Warn("failed to load config: " + err.Error())
		}
		omitAddresses, err := sdk.ParseOmitCameraStreamAddresses(raw)
		if err != nil {
			// The host set the key with a value this plugin cannot read; it
			// only does so once it no longer wants addresses.
			omitAddresses = true
			sdk.Log.Warn("unreadable " + sdk.CameraStreamAddressesConfigKey + "; omitting stream addresses")
		}

		ctx := context.Background()
		return runFleetOrSingleCheck(ctx, raw, cfg, batch, omitAddresses)
	})
}

func collectSingleCamera(ctx context.Context, cfg Config) (ResultDetails, []sdk.OCSFEvent, map[string]metricPoint, sdk.Status, error) {
	ptzCutoff := newAxisFleetBudget().before(ctx)
	eventCutoff := ptzCutoff.withhold(time.Until(ptzCutoff.deadline) / axisPTZReserveShare)
	client, err := newAxisHTTPClient(cfg, 10*time.Second)
	if err != nil {
		return ResultDetails{}, nil, nil, sdk.StatusUnknown, err
	}
	scheme, _ := cfg.NormalizedScheme()
	eventMode := effectiveEventMode(cfg)

	details := ResultDetails{
		CameraHost: cfg.Host,
		Endpoints:  make([]EndpointResult, 0, 6),
		StreamAuthMode: normalizeStreamAuthMode(
			cfg.StreamAuthMode,
			cfg.PasswordSecretRef,
		),
		CredentialRefID: strings.TrimSpace(cfg.PasswordSecretRef),
		Metadata: map[string]interface{}{
			"plugin":             "axis-camera",
			"base_url":           client.BaseURL(),
			"discover_streams":   cfg.DiscoverStreams,
			"collect_events":     cfg.CollectEvents,
			"event_mode":         eventMode,
			"auth_configured":    client.HasCredentials(),
			"collection_timeout": client.Timeout().String(),
		},
	}
	resultEvents := make([]sdk.OCSFEvent, 0, 4)

	basicInfo, basicRes := collectBasicDeviceInfo(ctx, client)
	details.Endpoints = append(details.Endpoints, basicRes...)
	if len(basicInfo) > 0 {
		details.DeviceInfo = basicInfo
	}

	apis, apiRes := collectAPIDiscovery(ctx, client)
	details.Endpoints = append(details.Endpoints, apiRes...)
	if len(apis) > 0 {
		details.DiscoveredAPIs = apis
	}

	if cfg.DiscoverStreams {
		streams, streamRes :=
			collectStreamInfo(
				ctx,
				client,
				axisRTSPHost(cfg),
				details.StreamAuthMode,
				details.CredentialRefID,
			)
		details.Endpoints = append(details.Endpoints, streamRes...)
		details.Streams = streams
	}

	var mqttStatus axisMQTTStatus
	switch eventMode {
	case axisEventModePullWebSocket:
		eventCtx := axisDeadlineContext{Context: ctx, deadline: eventCutoff.deadline}
		if cfg.CollectEvents && eventCtx.Err() == nil {
			wsPath := axisEventsWSPath(cfg.EventSources)
			authHeader := client.BuildWebSocketAuthHeader(eventCtx, wsPath)
			events, eventRes :=
				collectAxisEvents(
					eventCtx,
					scheme,
					axisHTTPBaseHost(cfg),
					authHeader,
					cfg.EventSources,
					cfg.EventTopicFilters,
					client.Timeout(),
					cfg.InsecureSkipVerify,
				)
			details.Endpoints = append(details.Endpoints, eventRes)
			resultEvents = append(resultEvents, events...)
		}
	case axisEventModeMQTTPush:
		if ctx.Err() == nil && len(details.DeviceInfo) > 0 {
			camID := firstNonEmpty(details.DeviceInfo, "S.Nbr", "SerialNumber", "Serial")
			if camID == "" {
				camID = strings.TrimSpace(cfg.Host)
			}
			var mqttEndpoints []EndpointResult
			mqttStatus, mqttEndpoints = reconcileAxisMQTTSingle(ctx, client, cfg, camID)
			details.Endpoints = append(details.Endpoints, mqttEndpoints...)
			if mqttStatus.State != "" {
				details.Metadata["mqtt_client_state"] = mqttStatus.State
			}
			if mqttStatus.ConnectionStatus != "" {
				details.Metadata["mqtt_connection_status"] = mqttStatus.ConnectionStatus
			}
			if mqttStatus.Unsupported {
				details.Metadata["mqtt_api_supported"] = false
			} else if mqttStatus.Supported {
				details.Metadata["mqtt_api_supported"] = true
			}
			if mqttStatus.Reconciled || mqttStatus.EventReconciled {
				details.Metadata["mqtt_reconciled"] = true
			}
			if mqttStatus.Warning != "" {
				details.Metadata["mqtt_warning"] = sanitizeAxisSecretText(mqttStatus.Warning, cfg.Password, cfg.MQTTPassword)
			}
			if mqttStatus.Error != "" {
				details.Metadata["mqtt_error"] = sanitizeAxisSecretText(mqttStatus.Error, cfg.Password, cfg.MQTTPassword)
			}
		}
	case axisEventModeDisabled:
		// Intentionally suppress event collection.
	}

	if len(details.DeviceInfo) > 0 {
		details.PTZ = collectAxisPTZ(ctx, client, ptzCutoff)
	}

	if client.UsedDigestAuth() {
		details.Metadata["auth_scheme"] = "digest"
	}

	details.Enrichment = buildEnrichment(details)
	details.CameraDescriptors = buildCameraDescriptors(details)
	attachMQTTDescriptorMetadata(details.CameraDescriptors, eventMode, cfg.CollectEvents, mqttStatus)
	healthMetrics := buildHealthMetrics(details, len(resultEvents))
	addMQTTHealthMetrics(healthMetrics, eventMode, mqttStatus)
	details.Health = healthMetricSnapshot(healthMetrics)
	status := deriveStatus(details, healthMetrics)
	if status == sdk.StatusCritical {
		details.CollectionError = sanitizeAxisSecretText(firstCollectionError(details.Endpoints), cfg.Password, cfg.MQTTPassword)
		if details.CollectionError == "" {
			details.CollectionError = axisDeviceInfoUnavailable
		}
	}

	return details, resultEvents, healthMetrics, status, nil
}

func runSingleCameraCheck(ctx context.Context, cfg Config, omitAddresses bool) (*sdk.Result, error) {
	details, resultEvents, healthMetrics, status, err := collectSingleCamera(ctx, cfg)
	if err != nil {
		return sdk.Unknown("configuration error: " + err.Error()), nil
	}
	scheme, _ := cfg.NormalizedScheme()
	details.InventoryComplete = (status == sdk.StatusOK || status == sdk.StatusWarning) && len(details.CameraDescriptors) > 0
	summary := buildSummary(details)
	if omitAddresses {
		omitAxisStreamAddresses(&details)
	}

	detailsJSON, err := json.Marshal(details)
	if err != nil {
		return nil, fmt.Errorf("marshal details: %w", err)
	}

	result := sdk.NewResult().
		WithStatus(status).
		WithSummary(summary).
		WithDetails(string(detailsJSON)).
		WithLabel("camera_host", cfg.Host).
		WithLabel("camera_scheme", scheme)

	if model := firstNonEmpty(details.DeviceInfo, "ProdNbr", "ProdFullName", "ProductFullName", "Brand"); model != "" {
		result.WithLabel("camera_model", model)
	}
	emitAxisTelemetry(resultEvents, cfg.Host)
	emitAxisMetricTelemetry(cfg.Host, healthMetrics)

	return result, nil
}

// Sequential polling and batched WebSocket collection use this budget to
// leave time for submission within the agent's default 10s run timeout.
const axisFleetRunBudget = 8 * time.Second

const axisFleetBudgetExhausted = "fleet run budget exhausted before this camera was polled"

// axisPTZReserveShare is the share of a budget event collection leaves to the
// PTZ pass that follows it.
const axisPTZReserveShare = 8

type axisFleetBudget struct {
	deadline time.Time
}

func newAxisFleetBudget() axisFleetBudget {
	return axisFleetBudget{deadline: time.Now().Add(axisFleetRunBudget)}
}

// before moves the deadline up to ctx's deadline when that comes first.
func (b axisFleetBudget) before(ctx context.Context) axisFleetBudget {
	if deadline, ok := ctx.Deadline(); ok && deadline.Before(b.deadline) {
		b.deadline = deadline
	}
	return b
}

// withhold is the budget ending d earlier.
func (b axisFleetBudget) withhold(d time.Duration) axisFleetBudget {
	b.deadline = b.deadline.Add(-d)
	return b
}

// requestTimeout shares what is left of the budget between the rounds of
// requests still to send, each round capped to timeout. ok is false once
// nothing is left.
func (b axisFleetBudget) requestTimeout(timeout time.Duration, rounds int) (time.Duration, bool) {
	share := time.Until(b.deadline)
	if rounds > 1 {
		share /= time.Duration(rounds)
	}
	if timeout < share {
		share = timeout
	}
	share = share.Truncate(time.Millisecond)
	return share, share > 0
}

// cameraWindow gives the next camera an equal share of the remaining budget
// across the cameras still to contact and caps its request timeout to that
// share, so one unreachable camera cannot consume the whole run. ok is false
// once the budget is spent.
func (b axisFleetBudget) cameraWindow(parent context.Context, cfg Config, camerasLeft int) (context.Context, Config, bool) {
	left := time.Until(b.deadline)
	if left <= 0 || camerasLeft <= 0 {
		return nil, cfg, false
	}
	share := left / time.Duration(camerasLeft)
	if timeout := cfg.ParsedTimeout(10 * time.Second); timeout < share {
		share = timeout
	}
	share = share.Truncate(time.Millisecond)
	if share <= 0 {
		return nil, cfg, false
	}
	cfg.TimeoutMS = 0
	cfg.Timeout = share.String()
	return axisDeadlineContext{Context: parent, deadline: time.Now().Add(share)}, cfg, true
}

// axisStepTimeout is timeout cut to the whole milliseconds left before ctx's
// deadline, since the host waits its own default for a zero timeout. ok is
// false once no whole millisecond is left.
func axisStepTimeout(ctx context.Context, timeout time.Duration) (time.Duration, bool) {
	if ctx.Err() != nil {
		return 0, false
	}
	if deadline, ok := ctx.Deadline(); ok {
		return axisFleetBudget{deadline: deadline}.requestTimeout(timeout, 1)
	}
	timeout = timeout.Truncate(time.Millisecond)
	return timeout, timeout > 0
}

// axisDeadlineContext reports its deadline through Err without the timer
// goroutine context.WithDeadline starts, which TinyGo's wasm target cannot
// schedule. Every request checks Err before it is sent.
type axisDeadlineContext struct {
	context.Context
	deadline time.Time
}

func axisSnapshotContext(parent context.Context) context.Context {
	deadline := time.Now().Add(cameraSnapshotTimeout)
	if earlier, ok := parent.Deadline(); ok && earlier.Before(deadline) {
		return parent
	}
	return axisDeadlineContext{Context: parent, deadline: deadline}
}

func (c axisDeadlineContext) Deadline() (time.Time, bool) {
	return c.deadline, true
}

func (c axisDeadlineContext) Err() error {
	if !time.Now().Before(c.deadline) {
		return context.DeadlineExceeded
	}
	return c.Context.Err()
}

//export stream_camera
func stream_camera() {
	cfg, err := loadStreamConfig()
	if err != nil {
		sdk.Log.Error("stream_camera configuration error: " + err.Error())
		return
	}

	cfg.Host = strings.TrimSpace(cfg.Host)
	if cfg.Host == "" {
		sdk.Log.Error("stream_camera configuration error: host is required")
		return
	}

	client, clientErr := newAxisHTTPClient(cfg.Config, 10*time.Second)
	if clientErr != nil {
		sdk.Log.Error("stream_camera configuration error: " + clientErr.Error())
		return
	}
	timeout := client.Timeout()

	if deviceInfo, _ := collectBasicDeviceInfo(context.Background(), client); len(deviceInfo) == 0 {
		sdk.Log.Error("stream_camera probe failed")
		return
	}

	if err := streamAxisRTSP(cfg, timeout); err != nil {
		sdk.Log.Error("stream_camera rtsp path failed: " + err.Error())
		return
	}
}

func collectBasicDeviceInfo(ctx context.Context, client cameraHTTPGetter) (map[string]string, []EndpointResult) {
	var deviceInfo map[string]string
	var basicRes *EndpointResult

	if res, supported := postJSONEndpoint(ctx, client, axisBasicDeviceInfoPath, basicDeviceInfoAllPropsBody); supported {
		if res.Error == "" && res.Status == http.StatusOK {
			if props, ok := parseBasicDeviceInfoJSON(res.Body); ok {
				res.KVCount = len(props)
				res.KVSample = sampleKeys(props, 8)
				trimmed := trimBody(res)
				basicRes = &trimmed
				deviceInfo = props
			}
		}

		if len(deviceInfo) == 0 && res.Error == "" &&
			(res.Status == http.StatusUnauthorized || res.Status == http.StatusForbidden || res.Status == http.StatusOK) {
			if unrestricted, ok := postJSONEndpoint(ctx, client, axisBasicDeviceInfoPath, basicDeviceInfoUnrestrictedPropsBody); ok {
				if unrestricted.Error == "" && unrestricted.Status == http.StatusOK {
					if props, parsed := parseBasicDeviceInfoJSON(unrestricted.Body); parsed {
						unrestricted.KVCount = len(props)
						unrestricted.KVSample = sampleKeys(props, 8)
						trimmed := trimBody(unrestricted)
						basicRes = &trimmed
						deviceInfo = props
					}
				}
				if basicRes == nil {
					trimmed := trimBody(unrestricted)
					basicRes = &trimmed
				}
			}
		}

		if basicRes == nil {
			trimmed := trimBody(res)
			basicRes = &trimmed
		}
	}

	if len(deviceInfo) > 0 {
		// Enrich with MACAddress / SoC / Architecture from param.cgi when available.
		paramRes := getEndpoint(ctx, client, axisParamDeviceInfoPath)
		if paramRes.Error == "" && paramRes.Status == http.StatusOK {
			if kv, err := axisref.ParseKeyValueBody(paramRes.Body); err == nil && len(kv) > 0 {
				normalized := normalizeParamDeviceInfo(kv)
				deviceInfo = mergeDeviceInfo(deviceInfo, normalized)
				paramRes.KVCount = len(kv)
				paramRes.KVSample = sampleKeys(kv, 8)
				return deviceInfo, []EndpointResult{*basicRes, trimBody(paramRes)}
			}
		}
		return deviceInfo, []EndpointResult{*basicRes}
	}

	// Legacy GET fallback for older AXIS firmware and simple test stubs.
	legacyPaths := []string{
		axisBasicDeviceInfoPath,
		"/axis-cgi/basicdeviceinfo.cgi?method=getAllProperties",
	}
	legacyResults := make([]EndpointResult, 0, len(legacyPaths)+1)
	for _, p := range legacyPaths {
		res := getEndpoint(ctx, client, p)
		if res.Error == "" && res.Status == http.StatusOK {
			if props, ok := parseBasicDeviceInfoJSON(res.Body); ok {
				res.KVCount = len(props)
				res.KVSample = sampleKeys(props, 8)
				legacyResults = append(legacyResults, trimBody(res))
				return props, legacyResults
			}
			if kv, err := axisref.ParseKeyValueBody(res.Body); err == nil && len(kv) > 0 {
				res.KVCount = len(kv)
				res.KVSample = sampleKeys(kv, 8)
				legacyResults = append(legacyResults, trimBody(res))
				return kv, legacyResults
			}
		}
		legacyResults = append(legacyResults, trimBody(res))
	}

	// Final fallback: classic param.cgi Brand/Properties/Network.
	paramRes := getEndpoint(ctx, client, axisParamDeviceInfoPath)
	if paramRes.Error == "" && paramRes.Status == http.StatusOK {
		if kv, err := axisref.ParseKeyValueBody(paramRes.Body); err == nil && len(kv) > 0 {
			normalized := normalizeParamDeviceInfo(kv)
			paramRes.KVCount = len(kv)
			paramRes.KVSample = sampleKeys(kv, 8)
			return normalized, []EndpointResult{trimBody(paramRes)}
		}
	}

	if basicRes != nil {
		return nil, []EndpointResult{markDeviceInfoUnusable(*basicRes)}
	}
	for i := range legacyResults {
		legacyResults[i] = markDeviceInfoUnusable(legacyResults[i])
	}
	return nil, legacyResults
}

const axisDeviceInfoUnavailable = "no usable device information was collected"

func markDeviceInfoUnusable(res EndpointResult) EndpointResult {
	if res.Error == "" && res.Status == http.StatusOK {
		res.Error = "response did not contain usable device information"
	}
	return res
}

func collectAPIDiscovery(ctx context.Context, client cameraHTTPGetter) (map[string]any, []EndpointResult) {
	var res EndpointResult
	if postRes, supported := postJSONEndpoint(ctx, client, axisAPIDiscoveryPath, apiDiscoveryListBody); supported {
		if postRes.Error == "" && postRes.Status == http.StatusOK {
			res = postRes
		} else if postRes.Status == http.StatusBadRequest || postRes.Status == http.StatusMethodNotAllowed ||
			postRes.Status == http.StatusNotFound {
			res = getEndpoint(ctx, client, axisAPIDiscoveryPath)
		} else {
			res = postRes
		}
	} else {
		res = getEndpoint(ctx, client, axisAPIDiscoveryPath)
	}

	if res.Status != http.StatusOK || res.Error != "" {
		return nil, []EndpointResult{trimBody(res)}
	}

	payload, err := normalizeAPIDiscoveryPayload([]byte(res.Body))
	if err != nil {
		res.Error = "invalid JSON: " + err.Error()
		return nil, []EndpointResult{trimBody(res)}
	}

	if apis, ok := payload["apis"].(map[string]string); ok {
		res.KVCount = len(apis)
	} else {
		res.KVCount = len(payload)
	}
	return payload, []EndpointResult{trimBody(res)}
}

func collectStreamInfo(
	ctx context.Context,
	client cameraHTTPGetter,
	host, authMode, credentialReferenceID string,
) ([]StreamInfo, []EndpointResult) {
	profiles, profileRes, failure := fetchAxisStreamProfiles(ctx, client)
	results := []EndpointResult{profileRes}

	// streamstatus.cgi is optional and returns 405 on modern AXIS OS 11+. Only
	// include it in endpoint results when the camera supports GET 200.
	if profileRes.Error == "" && profileRes.Status != http.StatusUnauthorized && profileRes.Status != http.StatusForbidden {
		statusRes := getEndpoint(ctx, client, "/axis-cgi/streamstatus.cgi")
		if statusRes.Error == "" && statusRes.Status == http.StatusOK {
			results = append(results, trimBody(statusRes))
		}
	}

	if failure != nil {
		return nil, results
	}

	source := "streamprofile.cgi"
	if len(profiles) == 0 {
		profiles = []axisref.StreamProfile{defaultAxisStreamProfile()}
		source = "default"
	}

	streams := make([]StreamInfo, 0, len(profiles))
	for _, profile := range profiles {
		streams = append(streams, StreamInfo{
			ID:                    axisStreamProfileID(profile),
			Protocol:              "rtsp",
			URL:                   buildRTSPURL(host, profile.Parameters),
			AuthMode:              authMode,
			CredentialReferenceID: strings.TrimSpace(credentialReferenceID),
			Source:                source,
		})
	}

	return streams, results
}

// axisStreamProfileID is the id a stream profile is reported under, and so the
// vendor_profile_id a resolution request names: its name, else its key.
func axisStreamProfileID(profile axisref.StreamProfile) string {
	if strings.TrimSpace(profile.Name) != "" {
		return profile.Name
	}
	return profile.ID
}

func axisEventsWSPath(sources string) string {
	sources = strings.TrimSpace(sources)
	if sources == "" {
		sources = "events"
	}
	return "/vapix/ws-data-stream?sources=" + sources
}

func collectAxisEvents(
	ctx context.Context,
	scheme,
	host,
	authHeader,
	sources,
	topicFiltersRaw string,
	timeout time.Duration,
	insecureSkipVerify bool,
) ([]sdk.OCSFEvent, EndpointResult) {
	wsScheme := "ws"
	if scheme == "https" {
		wsScheme = "wss"
	}

	wsPath := axisEventsWSPath(sources)
	wsURL := fmt.Sprintf("%s://%s%s", wsScheme, host, wsPath)
	headers := axisEventHeaders(authHeader)

	result := EndpointResult{Path: "/vapix/ws-data-stream"}
	connectTimeout, ok := axisStepTimeout(ctx, timeout)
	if !ok {
		result.Error = "websocket connect skipped: " + axisFleetBudgetExhausted
		return nil, result
	}
	conn, err := axisEventWebSocketConnect(wsURL, headers, connectTimeout, insecureSkipVerify)
	if err != nil {
		result.Error = "websocket connect failed: " + err.Error()
		return nil, result
	}
	defer func() { _ = conn.Close() }()

	eventFilters := buildAxisEventFilterList(topicFiltersRaw)

	configReq := map[string]interface{}{
		"apiVersion": "1.0",
		"method":     "events:configure",
		"params": map[string]interface{}{
			"eventFilterList": eventFilters,
		},
	}

	reqBytes, _ := json.Marshal(configReq)
	sendTimeout, ok := axisStepTimeout(ctx, timeout)
	if !ok {
		result.Error = "websocket configure skipped: " + axisFleetBudgetExhausted
		return nil, result
	}
	if sendErr := conn.Send(reqBytes, sendTimeout); sendErr != nil {
		result.Error = "websocket configure failed: " + sendErr.Error()
		return nil, result
	}

	events := make([]sdk.OCSFEvent, 0, 4)
	buf := make([]byte, 16384)
	for i := 0; i < 8 && len(events) < 4; i++ {
		read, ok := axisStepTimeout(ctx, 800*time.Millisecond)
		if !ok {
			break
		}
		n, recvErr := conn.Recv(buf, read)
		if recvErr != nil || n <= 0 {
			break
		}
		if configErr := axisConfigureError(buf[:n]); configErr != "" {
			result.Error = "websocket configure rejected: " + configErr
			return nil, result
		}
		if evt := mapAxisWSEvent(buf[:n]); evt != nil {
			events = append(events, *evt)
		}
	}

	result.Status = 200
	result.EventCount = len(events)
	return events, result
}

func axisEventHeaders(authHeader string) map[string]string {
	authHeader = strings.TrimSpace(authHeader)
	if authHeader == "" {
		return nil
	}

	return map[string]string{"Authorization": authHeader}
}

func buildAxisEventFilterList(raw string) []map[string]string {
	filters := parseAxisTopicFilters(raw)
	if len(filters) == 0 {
		return []map[string]string{{"topicFilter": ""}}
	}

	out := make([]map[string]string, 0, len(filters))
	for _, filter := range filters {
		out = append(out, map[string]string{"topicFilter": filter})
	}
	return out
}

func parseAxisTopicFilters(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}

	seen := make(map[string]struct{})
	filters := make([]string, 0, 4)

	for _, part := range strings.FieldsFunc(raw, func(r rune) bool {
		return r == ',' || r == '\n' || r == '\r'
	}) {
		filter := strings.TrimSpace(part)
		if filter == "" {
			continue
		}
		if _, ok := seen[filter]; ok {
			continue
		}
		seen[filter] = struct{}{}
		filters = append(filters, filter)
	}

	return filters
}

func axisConfigureError(data []byte) string {
	var payload struct {
		Error *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(data, &payload); err != nil || payload.Error == nil {
		return ""
	}
	return fmt.Sprintf("error %d: %s", payload.Error.Code, strings.TrimSpace(payload.Error.Message))
}

func mapAxisWSEvent(data []byte) *sdk.OCSFEvent {
	var payload map[string]interface{}
	if err := json.Unmarshal(data, &payload); err != nil {
		return nil
	}

	// Skip control responses such as {"apiVersion":"1.0","method":"events:configure","data":{}}.
	method, _ := payload["method"].(string)
	params, hasParams := payload["params"].(map[string]interface{})
	var notification map[string]interface{}
	if hasParams {
		notification, _ = params["notification"].(map[string]interface{})
	}
	if strings.EqualFold(strings.TrimSpace(method), "events:configure") {
		return nil
	}
	if method != "" && notification == nil {
		return nil
	}

	message := "AXIS event received"
	var eventTime time.Time
	var hasEventTime bool
	if notification != nil {
		if topic, ok := notification["topic"].(string); ok && strings.TrimSpace(topic) != "" {
			message = "AXIS event: " + topic
		}
		if ts, ok := parseAxisEventTimestamp(notification["timestamp"]); ok {
			eventTime = ts
			hasEventTime = true
		}
		// Surface message.source onto notification.source when absent so the
		// display contract's notification.source fact renders AXIS OS 11 events.
		if _, hasSource := notification["source"]; !hasSource {
			if msgMap, ok := notification["message"].(map[string]interface{}); ok {
				if src, ok := msgMap["source"]; ok {
					notification["source"] = src
				}
			}
		}
	}

	event := sdk.NewOCSFEventLogActivity(message, sdk.SeverityInfo)
	event.LogProvider = axisSignalSchemaProducerID
	event.LogName = "vapix_events"
	if hasEventTime {
		event.Time = eventTime
	}
	if event.Unmapped == nil {
		event.Unmapped = map[string]interface{}{}
	}
	event.Unmapped["axis_ws_payload"] = payload
	return &event
}

func parseAxisEventTimestamp(raw interface{}) (time.Time, bool) {
	switch v := raw.(type) {
	case float64:
		if v <= 0 {
			return time.Time{}, false
		}
		return time.UnixMilli(int64(v)).UTC(), true
	case int64:
		if v <= 0 {
			return time.Time{}, false
		}
		return time.UnixMilli(v).UTC(), true
	case string:
		trimmed := strings.TrimSpace(v)
		if trimmed == "" {
			return time.Time{}, false
		}
		if parsed, err := strconv.ParseInt(trimmed, 10, 64); err == nil && parsed > 0 {
			return time.UnixMilli(parsed).UTC(), true
		}
		if parsed, err := time.Parse(time.RFC3339, trimmed); err == nil {
			return parsed.UTC(), true
		}
		return time.Time{}, false
	default:
		return time.Time{}, false
	}
}

func buildEnrichment(details ResultDetails) map[string]any {
	if len(details.Streams) == 0 && len(details.DeviceInfo) == 0 {
		return nil
	}

	identity := map[string]string{}
	if serial := firstNonEmpty(details.DeviceInfo, "S.Nbr", "SerialNumber", "Serial"); serial != "" {
		identity["serial"] = serial
	}
	if mac := firstNonEmpty(details.DeviceInfo, "MACAddress", "root.Network.eth0.MACAddress", "Network.HWaddress", "root.Network.HWaddress"); mac != "" {
		identity["mac"] = mac
	}

	enrichment := map[string]any{
		"identity": identity,
		"camera": map[string]any{
			"model":    firstNonEmpty(details.DeviceInfo, "ProdNbr", "ProdFullName", "ProductFullName"),
			"firmware": firstNonEmpty(details.DeviceInfo, "Version", "FirmwareVersion"),
			"vendor":   "AXIS",
		},
		"streams": details.Streams,
		"source": map[string]any{
			"plugin_id": "axis-camera",
		},
	}

	return enrichment
}

func buildCameraDescriptors(details ResultDetails) []CameraDescriptor {
	deviceUID := firstNonEmpty(
		details.DeviceInfo,
		"S.Nbr",
		"SerialNumber",
		"Serial",
		"MACAddress",
		"root.Network.eth0.MACAddress",
		"Network.HWaddress",
		"root.Network.HWaddress",
	)
	if deviceUID == "" {
		deviceUID = strings.TrimSpace(details.CameraHost)
	}

	cameraID := firstNonEmpty(details.DeviceInfo, "S.Nbr", "SerialNumber", "Serial")
	if cameraID == "" {
		cameraID = strings.TrimSpace(details.CameraHost)
	}

	if deviceUID == "" || cameraID == "" {
		return nil
	}

	descriptor := CameraDescriptor{
		DeviceUID:   deviceUID,
		Vendor:      "axis",
		CameraID:    cameraID,
		DisplayName: firstNonEmpty(details.DeviceInfo, "ProdFullName", "ProductFullName", "ProdNbr", "Brand", "ProdShortName"),
		SourceURL:   firstStreamURL(details.Streams),
		Metadata: map[string]interface{}{
			"camera_host": details.CameraHost,
			"plugin_id":   "axis-camera",
		},
		PTZ:        details.PTZ,
		SensorKind: axisSensorKind(details.DeviceInfo),
	}

	if descriptor.DisplayName == "" {
		descriptor.DisplayName = details.CameraHost
	}

	for _, stream := range details.Streams {
		profile := CameraStreamProfile{
			ProfileName:       strings.TrimSpace(stream.ID),
			VendorProfileID:   strings.TrimSpace(stream.ID),
			SourceURLOverride: strings.TrimSpace(stream.URL),
			RTSPTransport:     "tcp",
			CodecHint:         codecFromRTSPURL(stream.URL),
			Metadata: map[string]interface{}{
				"auth_mode":               stream.AuthMode,
				"credential_reference_id": stream.CredentialReferenceID,
				"source":                  stream.Source,
			},
		}
		addAxisStreamSize(profile.Metadata, stream.URL)
		if profile.ProfileName == "" {
			profile.ProfileName = axisDefaultProfileID
		}
		descriptor.StreamProfiles = append(descriptor.StreamProfiles, profile)
	}

	return []CameraDescriptor{descriptor}
}

func firstCollectionError(endpoints []EndpointResult) string {
	for _, ep := range endpoints {
		if strings.TrimSpace(ep.Error) != "" {
			return fmt.Sprintf("%s: %s", ep.Path, strings.TrimSpace(ep.Error))
		}
		if ep.Status >= 400 {
			return fmt.Sprintf("%s: HTTP %d", ep.Path, ep.Status)
		}
	}
	return ""
}

func buildSummary(details ResultDetails) string {
	success := countSuccessfulEndpoints(details.Endpoints)
	model := firstNonEmpty(details.DeviceInfo, "ProdNbr", "ProdFullName", "ProductFullName")
	if model == "" {
		model = "unknown-model"
	}

	summary := fmt.Sprintf("AXIS %s: %d/%d endpoint checks ok, %d streams", model, success, len(details.Endpoints), len(details.Streams))
	if errText := strings.TrimSpace(details.CollectionError); errText != "" {
		summary += " (" + errText + ")"
	}
	return summary
}

func deriveStatus(details ResultDetails, metrics map[string]metricPoint) sdk.Status {
	total := len(details.Endpoints)
	if total == 0 {
		return sdk.StatusUnknown
	}
	success := countSuccessfulEndpoints(details.Endpoints)
	if metric, ok := metrics["endpoint_success_total"]; ok {
		success = int(metric.Value)
	}
	if success == 0 || len(details.DeviceInfo) == 0 {
		return sdk.StatusCritical
	}
	if requestedStreamDiscovery(details) && len(details.Streams) == 0 {
		return sdk.StatusWarning
	}
	if metric, ok := metrics["stream_status_total"]; ok && metric.Value == 0 && len(details.Streams) > 0 {
		return sdk.StatusWarning
	}
	if success < total {
		return sdk.StatusWarning
	}
	return sdk.StatusOK
}

func normalizeStreamAuthMode(raw, credentialReferenceID string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "none":
		return "none"
	case "basic":
		return "basic"
	case "digest":
		return "digest"
	case "unknown", "":
		if strings.TrimSpace(credentialReferenceID) != "" {
			return "unknown"
		}
		return "none"
	case "basic_or_digest":
		return "unknown"
	default:
		if strings.TrimSpace(credentialReferenceID) != "" {
			return "unknown"
		}
		return "unknown"
	}
}

func buildHealthMetrics(details ResultDetails, eventCount int) map[string]metricPoint {
	success := countSuccessfulEndpoints(details.Endpoints)
	total := len(details.Endpoints)
	failure := total - success

	metrics := map[string]metricPoint{
		"endpoint_success_total": {Value: float64(success), Unit: "count"},
		"endpoint_failure_total": {Value: float64(failure), Unit: "count"},
		"endpoint_total":         {Value: float64(total), Unit: "count"},
		"stream_total":           {Value: float64(len(details.Streams)), Unit: "count"},
		"event_total":            {Value: float64(eventCount), Unit: "count"},
	}

	if total > 0 {
		metrics["endpoint_success_ratio"] = metricPoint{
			Value: float64(success) / float64(total),
			Unit:  "ratio",
		}
	}

	if streamStatus := extractStreamStatusTotal(details.Endpoints); streamStatus >= 0 {
		metrics["stream_status_total"] = metricPoint{
			Value: float64(streamStatus),
			Unit:  "count",
		}
	}

	if uptimeSeconds, ok := extractMetricSeconds(details.DeviceInfo,
		"Uptime",
		"SystemUptime",
		"root.Properties.System.Uptime",
	); ok {
		metrics["uptime_seconds"] = metricPoint{Value: uptimeSeconds, Unit: "seconds"}
	}

	if storageFreeBytes, ok := extractMetricBytes(details.DeviceInfo,
		"FreeStorage",
		"DiskFree",
		"Storage.Free",
		"root.Storage.Free",
	); ok {
		metrics["storage_free_bytes"] = metricPoint{Value: storageFreeBytes, Unit: "bytes"}
	}

	return metrics
}

func healthMetricSnapshot(metrics map[string]metricPoint) map[string]float64 {
	if len(metrics) == 0 {
		return nil
	}

	snapshot := make(map[string]float64, len(metrics))
	for key, point := range metrics {
		snapshot[key] = point.Value
	}
	return snapshot
}

func countSuccessfulEndpoints(results []EndpointResult) int {
	total := 0
	for _, r := range results {
		if r.Status >= 200 && r.Status < 300 && r.Error == "" {
			total++
		}
	}
	return total
}

func requestedStreamDiscovery(details ResultDetails) bool {
	for _, endpoint := range details.Endpoints {
		if endpoint.Path == axisStreamProfilePath ||
			endpoint.Path == axisStreamProfileListPath ||
			endpoint.Path == axisParamStreamPath ||
			endpoint.Path == "/axis-cgi/streamstatus.cgi" {
			return true
		}
	}
	return false
}

func extractStreamStatusTotal(results []EndpointResult) int {
	for _, result := range results {
		if result.Path != "/axis-cgi/streamstatus.cgi" || strings.TrimSpace(result.Body) == "" {
			continue
		}

		kv, err := axisref.ParseKeyValueBody(result.Body)
		if err != nil {
			continue
		}

		for _, key := range []string{"Streams", "StreamCount", "ActiveStreams"} {
			if value, ok := kv[key]; ok {
				if parsed, ok := parseFloatMetric(value); ok {
					return int(parsed)
				}
			}
		}
	}

	return -1
}

func extractMetricSeconds(deviceInfo map[string]string, keys ...string) (float64, bool) {
	for _, key := range keys {
		if value := strings.TrimSpace(deviceInfo[key]); value != "" {
			return parseFloatMetric(value)
		}
	}
	return 0, false
}

func extractMetricBytes(deviceInfo map[string]string, keys ...string) (float64, bool) {
	for _, key := range keys {
		if value := strings.TrimSpace(deviceInfo[key]); value != "" {
			return parseSizeMetricBytes(value)
		}
	}
	return 0, false
}

func parseFloatMetric(raw string) (float64, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, false
	}

	value, err := strconv.ParseFloat(raw, 64)
	if err != nil {
		return 0, false
	}
	return value, true
}

func parseSizeMetricBytes(raw string) (float64, bool) {
	raw = strings.TrimSpace(strings.ToUpper(raw))
	if raw == "" {
		return 0, false
	}

	multiplier := 1.0
	switch {
	case strings.HasSuffix(raw, "TB"):
		multiplier = 1024 * 1024 * 1024 * 1024
		raw = strings.TrimSpace(strings.TrimSuffix(raw, "TB"))
	case strings.HasSuffix(raw, "GB"):
		multiplier = 1024 * 1024 * 1024
		raw = strings.TrimSpace(strings.TrimSuffix(raw, "GB"))
	case strings.HasSuffix(raw, "MB"):
		multiplier = 1024 * 1024
		raw = strings.TrimSpace(strings.TrimSuffix(raw, "MB"))
	case strings.HasSuffix(raw, "KB"):
		multiplier = 1024
		raw = strings.TrimSpace(strings.TrimSuffix(raw, "KB"))
	case strings.HasSuffix(raw, "B"):
		raw = strings.TrimSpace(strings.TrimSuffix(raw, "B"))
	}

	value, ok := parseFloatMetric(raw)
	if !ok {
		return 0, false
	}
	return value * multiplier, true
}

func firstNonEmpty(m map[string]string, keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(m[k]); v != "" {
			return v
		}
	}
	return ""
}

func sampleKeys(m map[string]string, limit int) []string {
	if len(m) == 0 || limit <= 0 {
		return nil
	}
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	if len(keys) > limit {
		keys = keys[:limit]
	}
	return keys
}

func buildRTSPURL(host string, params map[string]string) string {
	base := fmt.Sprintf("rtsp://%s/axis-media/media.amp", host)
	if len(params) == 0 {
		return base
	}
	query := url.Values{}
	for key, value := range params {
		query.Set(key, value)
	}
	return base + "?" + query.Encode()
}

func firstStreamURL(streams []StreamInfo) string {
	for _, stream := range streams {
		if url := strings.TrimSpace(stream.URL); url != "" {
			return url
		}
	}
	return ""
}

func codecFromRTSPURL(url string) string {
	parts := strings.SplitN(url, "?", 2)
	if len(parts) != 2 || strings.TrimSpace(parts[1]) == "" {
		return ""
	}

	for _, pair := range strings.Split(parts[1], "&") {
		key, value, ok := strings.Cut(pair, "=")
		if !ok {
			continue
		}
		if key == "videocodec" {
			return value
		}
	}

	return ""
}

func trimBody(in EndpointResult) EndpointResult {
	out := in
	const maxBody = 256
	if len(out.Body) > maxBody {
		out.Body = out.Body[:maxBody]
	}
	return out
}

func main() {}
