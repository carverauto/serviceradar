package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"

	"github.com/carverauto/serviceradar/contrib/plugins/go/axis/internal/axisref"
)

const axisMaxSummaryWarnings = 20

// axisEmbeddedInventoryMaxBytes bounds descriptors and streams embedded in
// submit_result when inventory cannot be streamed, leaving headroom under the
// host's 2 MiB result ceiling for the fleet summary and metadata.
const axisEmbeddedInventoryMaxBytes = axisHostMaxBufferBytes * 3 / 4

// fleetInventory streams camera descriptors through emit_inventory_batch and
// embeds whatever the host did not admit into the fleet result, bounded by
// axisEmbeddedInventoryMaxBytes.
type fleetInventory struct {
	streamDisabled      bool
	streamedDescriptors int
	streamedBatches     int
	embeddedBytes       int
	truncated           bool
}

// add delivers one page of descriptors and returns a warning when the host
// failed to admit descriptors for a reason other than an ungranted capability.
func (inv *fleetInventory) add(details *ResultDetails, descriptors []CameraDescriptor, streams []StreamInfo) string {
	if len(descriptors) == 0 {
		return ""
	}
	pending := descriptors
	var warning string
	if !inv.streamDisabled {
		admitted, batches, code, err := emitCameraDescriptorBatch(descriptors)
		inv.streamedDescriptors += admitted
		inv.streamedBatches += batches
		if err == nil {
			return ""
		}
		pending = descriptors[admitted:]
		unsupported := errors.Is(err, errHostABIUnsupported)
		if unsupported || code == hostErrCodeInternal {
			inv.streamDisabled = true
		}
		if !unsupported || inv.streamedDescriptors > 0 {
			warning = fmt.Sprintf("emit_inventory_batch admitted %d of %d descriptors: %v", admitted, len(descriptors), err)
		}
	}
	inv.embed(details, pending, streams)
	return warning
}

func (inv *fleetInventory) embed(details *ResultDetails, descriptors []CameraDescriptor, streams []StreamInfo) {
	for _, descriptor := range descriptors {
		if !inv.reserve(descriptor) {
			return
		}
		details.CameraDescriptors = append(details.CameraDescriptors, descriptor)
	}
	for _, stream := range streams {
		if !inv.reserve(stream) {
			return
		}
		details.Streams = append(details.Streams, stream)
	}
}

func (inv *fleetInventory) reserve(item any) bool {
	if inv.truncated {
		return false
	}
	raw, err := json.Marshal(item)
	if err != nil || inv.embeddedBytes+len(raw) > axisEmbeddedInventoryMaxBytes {
		inv.truncated = true
		return false
	}
	inv.embeddedBytes += len(raw) + 1
	return true
}

// streamed reports whether every delivered descriptor reached the host
// through emit_inventory_batch.
func (inv *fleetInventory) streamed(details *ResultDetails) bool {
	return inv.streamedDescriptors > 0 && len(details.CameraDescriptors) == 0 && !inv.truncated
}

func (inv *fleetInventory) annotate(details *ResultDetails) {
	if inv.streamedDescriptors > 0 {
		details.Metadata["streamed_descriptors"] = inv.streamedDescriptors
		details.Metadata["streamed_batches"] = inv.streamedBatches
	}
	if inv.truncated {
		details.InventoryComplete = false
		details.Metadata["inventory_truncated"] = true
	}
}

const axisEmbeddedInventoryTruncated = "embedded inventory exceeded the result size limit; inventory is incomplete"

type compactPluginInputMeta struct {
	Name      string `json:"name"`
	Entity    string `json:"entity"`
	Delivery  string `json:"delivery"`
	ItemCount *int   `json:"item_count"`
	Items     []any  `json:"items"`
}

type compactPluginInputsProbe struct {
	Schema string                   `json:"schema"`
	Inputs []compactPluginInputMeta `json:"inputs"`
}

type parsedInputLayout struct {
	isEnvelope       bool
	hasPaginated     bool
	paginatedEmpty   bool
	deviceInputNames []string
	// An explicit zero means the input is empty. Without a count, reserve
	// room for at least one target until the host reports the total.
	deviceInputCounts []int
	allInputsDevice   bool
}

func inspectPluginInputsLayout(raw []byte) parsedInputLayout {
	if !looksLikePluginInputs(raw) {
		return parsedInputLayout{}
	}
	var probe compactPluginInputsProbe
	if err := json.Unmarshal(raw, &probe); err != nil {
		return parsedInputLayout{isEnvelope: true, allInputsDevice: true}
	}

	layout := parsedInputLayout{
		isEnvelope:      true,
		allInputsDevice: true,
	}
	allZeroPaginated := true
	for _, in := range probe.Inputs {
		entity := strings.TrimSpace(in.Entity)
		isDevice := entity == "" || strings.EqualFold(entity, "devices")
		if !isDevice {
			layout.allInputsDevice = false
			continue
		}
		if name := strings.TrimSpace(in.Name); name != "" {
			layout.deviceInputNames = append(layout.deviceInputNames, name)
			count := max(len(in.Items), 1)
			if in.ItemCount != nil {
				count = *in.ItemCount
			}
			layout.deviceInputCounts = append(layout.deviceInputCounts, count)
		}
		if strings.EqualFold(strings.TrimSpace(in.Delivery), axisTargetDeliveryPaginatedKey) && len(in.Items) == 0 {
			layout.hasPaginated = true
			if in.ItemCount == nil || *in.ItemCount > 0 {
				allZeroPaginated = false
			}
		}
	}
	if layout.hasPaginated && allZeroPaginated {
		layout.paginatedEmpty = true
	}
	return layout
}

type batchCallSpec struct {
	camIdx int
	req    sdk.HTTPRequest
}

type batchHTTPExecutor struct {
	baseCfg          Config
	concurrency      int
	pageSize         int
	timeoutMS        int
	respBuf          []byte
	batchUnsupported bool
	usedBatchHTTP    bool
	budget           axisFleetBudget
	ptzSpent         time.Duration
}

func newBatchHTTPExecutor(cfg Config) *batchHTTPExecutor {
	timeoutMS := int(cfg.ParsedTimeout(10 * time.Second).Milliseconds())
	if timeoutMS <= 0 {
		timeoutMS = 10000
	}
	pageSize, concurrency := effectiveFleetBatchSettings(cfg)
	return &batchHTTPExecutor{
		baseCfg:     cfg,
		concurrency: concurrency,
		pageSize:    pageSize,
		timeoutMS:   timeoutMS,
		budget:      newAxisFleetBudget(),
	}
}

func (b *batchHTTPExecutor) toWireRequest(client *axisHTTPClient, req sdk.HTTPRequest) batchHTTPRequestItem {
	method := strings.ToUpper(strings.TrimSpace(req.Method))
	if method == "" {
		method = http.MethodGet
	}
	headers := make(map[string]string, len(req.Headers)+1)
	for k, v := range req.Headers {
		headers[k] = v
	}
	if _, hasAuth := headers["Authorization"]; !hasAuth && client != nil {
		if auth := client.cachedAuthHeader(method, req.URL); auth != "" {
			headers["Authorization"] = auth
		}
	}

	timeoutMS := req.TimeoutMS
	if timeoutMS <= 0 && client != nil {
		timeoutMS = int(client.Timeout().Milliseconds())
	}
	if timeoutMS <= 0 {
		timeoutMS = b.timeoutMS
	}

	insecureSkipVerify := b.baseCfg.InsecureSkipVerify
	if client != nil {
		insecureSkipVerify = client.insecureSkipVerify
	}

	wire := batchHTTPRequestItem{
		Method:             method,
		URL:                req.URL,
		ResponseMode:       sdk.ResponseModeEnvelope,
		TimeoutMS:          timeoutMS,
		InsecureSkipVerify: insecureSkipVerify,
	}
	if len(headers) > 0 {
		wire.Headers = headers
	}
	if len(req.Body) > 0 {
		wire.Body = string(req.Body)
	}
	return wire
}

// execute runs a slice of per-camera requests concurrently through
// env.http_request_batch and automatically performs one batched Digest/Basic
// challenge-response retry for any camera that answered HTTP 401.
func (b *batchHTTPExecutor) execute(cameras []*fleetCameraState, specs []batchCallSpec) ([]batchHTTPResult, error) {
	return b.executeBefore(cameras, specs, nil)
}

// executeBefore is execute with an optional cutoff: no host call is made once
// it has passed, and each one may use only what is left before it. Challenge
// retries cut short by the cutoff leave their first answers.
func (b *batchHTTPExecutor) executeBefore(
	cameras []*fleetCameraState,
	specs []batchCallSpec,
	cutoff *axisFleetBudget,
) ([]batchHTTPResult, error) {
	if len(specs) == 0 {
		return nil, nil
	}
	if b.batchUnsupported {
		return nil, errHostABIUnsupported
	}

	wireReqs := make([]batchHTTPRequestItem, len(specs))
	for i, spec := range specs {
		wireReqs[i] = b.toWireRequest(cameras[spec.camIdx].client, spec.req)
	}

	results, nextBuf, _, err := executeHTTPRequestBatch(wireReqs, b.concurrency, b.respBuf, cutoff)
	b.respBuf = nextBuf
	if err != nil {
		if errors.Is(err, errHostABIUnsupported) {
			b.batchUnsupported = true
		}
		return nil, err
	}
	b.usedBatchHTTP = true

	// Collect 401 challenges and retry them together in one concurrent batch.
	var retryIndices []int
	var retryWire []batchHTTPRequestItem
	for i, res := range results {
		if !res.OK || res.Response == nil || res.Response.Status != http.StatusUnauthorized {
			continue
		}
		client := cameras[specs[i].camIdx].client
		if !client.HasCredentials() {
			continue
		}
		method := wireReqs[i].Method
		header := client.answerChallenge(method, wireReqs[i].URL, res.Response.Header("WWW-Authenticate"))
		if header == "" {
			continue
		}
		retryReq := cloneRequestWithAuth(specs[i].req, header)
		retryIndices = append(retryIndices, i)
		retryWire = append(retryWire, b.toWireRequest(client, retryReq))
	}

	if len(retryWire) > 0 {
		retryResults, nextBuf, _, retryErr := executeHTTPRequestBatch(retryWire, b.concurrency, b.respBuf, cutoff)
		b.respBuf = nextBuf
		if retryErr != nil && cutoff != nil {
			return results, nil
		}
		if retryErr != nil {
			return nil, retryErr
		}
		for j, origIdx := range retryIndices {
			results[origIdx] = retryResults[j]
		}
	}

	return results, nil
}

// requestRounds is how many rounds of concurrent requests n requests take,
// counting the chunks the host batch is split into.
func (b *batchHTTPExecutor) requestRounds(n int) int {
	rounds := 0
	for n > 0 {
		chunk := min(n, axisHTTPBatchMaxItems)
		rounds += (chunk + b.concurrency - 1) / b.concurrency
		n -= chunk
	}
	return rounds
}

type fleetCameraState struct {
	target         axisTarget
	cfg            Config
	eventMode      string
	client         *axisHTTPClient
	details        ResultDetails
	deviceInfo     map[string]string
	basicRes       *EndpointResult
	gotJSONBasic   bool
	streams        []StreamInfo
	streamAuthFail bool
	streamResolved bool
	// noStreamProfiles marks a camera that confirmed an empty profile list.
	noStreamProfiles bool
	events           []sdk.OCSFEvent
	mqttStatus       axisMQTTStatus
	mqttParsed       mqttClientStatusData
	mqttNeedAct      bool
	eventsSkipped    bool
	clientErr        string
}

func (c *fleetCameraState) toEndpointResult(path string, res batchHTTPResult) EndpointResult {
	if !res.OK || res.Response == nil {
		msg := res.Error
		if msg == "" {
			msg = fmt.Sprintf("host error %d", res.ErrorCode)
		}
		return EndpointResult{
			Path:  path,
			Error: sanitizeAxisSecretText(msg, c.cfg.Password, c.cfg.MQTTPassword),
		}
	}
	return EndpointResult{
		Path:       path,
		Status:     res.Response.Status,
		DurationMS: res.Response.Duration.Milliseconds(),
		BodyBytes:  len(res.Response.Body),
		Body:       string(res.Response.Body),
		Duration:   res.Response.Duration,
	}
}

func (c *fleetCameraState) cameraIDForMQTT() string {
	return axisCameraID(c.deviceInfo, c.details.CameraEndpoint)
}

func (b *batchHTTPExecutor) pollPage(
	ctx context.Context,
	targets []axisTarget,
	defaultEventMode string,
	fleetCamerasLeft int,
) ([]*fleetCameraState, error) {
	cameras := make([]*fleetCameraState, len(targets))
	anyDiscoverStreams := false

	for i, target := range targets {
		camCfg, resolveErr := resolveTargetConfig(b.baseCfg, target)
		if resolveErr != nil {
			cameras[i] = &fleetCameraState{
				target:    target,
				cfg:       b.baseCfg,
				eventMode: defaultEventMode,
				details: ResultDetails{
					CameraHost:     target.Host,
					CameraEndpoint: target.Host,
					Endpoints:      make([]EndpointResult, 0),
					Metadata: map[string]interface{}{
						"plugin": "axis-camera",
					},
				},
				clientErr: sanitizeAxisSecretText(resolveErr.Error(), b.baseCfg.Password, b.baseCfg.MQTTPassword),
			}
			continue
		}

		camEventMode := effectiveEventMode(camCfg)
		camAuthMode := normalizeStreamAuthMode(camCfg.StreamAuthMode, camCfg.PasswordSecretRef)
		camCredRefID := strings.TrimSpace(camCfg.PasswordSecretRef)
		client, err := newAxisHTTPClient(camCfg, 10*time.Second)
		state := &fleetCameraState{
			target:    target,
			cfg:       camCfg,
			eventMode: camEventMode,
			client:    client,
			details: ResultDetails{
				CameraHost:      target.Host,
				CameraEndpoint:  axisHTTPBaseHost(camCfg),
				Endpoints:       make([]EndpointResult, 0, 6),
				StreamAuthMode:  camAuthMode,
				CredentialRefID: camCredRefID,
				Metadata: map[string]interface{}{
					"plugin":           "axis-camera",
					"discover_streams": camCfg.DiscoverStreams,
					"collect_events":   camCfg.CollectEvents,
					"event_mode":       camEventMode,
				},
			},
		}
		if err != nil {
			state.clientErr = sanitizeCameraSecretText(err.Error(), b.baseCfg, camCfg)
		} else {
			if camCfg.DiscoverStreams {
				anyDiscoverStreams = true
			}
			state.details.Metadata["base_url"] = client.BaseURL()
			state.details.Metadata["auth_configured"] = client.HasCredentials()
			state.details.Metadata["collection_timeout"] = client.Timeout().String()
		}
		cameras[i] = state
	}

	// Phase 1: Basic device info (JSON-RPC POST + fallbacks + param.cgi enrichment).
	if err := b.collectBasicDeviceInfoBatch(cameras); err != nil {
		return nil, err
	}

	// Phase 2: API discovery (JSON-RPC POST + legacy GET fallback on 400/404/405).
	if err := b.collectAPIDiscoveryBatch(cameras); err != nil {
		return nil, err
	}

	// Phase 3: Stream profile discovery (for cameras with discover_streams enabled).
	if anyDiscoverStreams {
		if err := b.collectStreamInfoBatch(cameras); err != nil {
			return nil, err
		}
		b.collectDefaultStreamsBatch(cameras)
	}

	// Phase 4: Events / MQTT according to each camera's effective event_mode.
	var wsCameras []*fleetCameraState
	var mqttCameras []*fleetCameraState
	for _, cam := range cameras {
		if cam.client == nil || len(cam.deviceInfo) == 0 {
			continue
		}
		switch cam.eventMode {
		case axisEventModePullWebSocket:
			if cam.cfg.CollectEvents {
				wsCameras = append(wsCameras, cam)
			}
		case axisEventModeMQTTPush:
			mqttCameras = append(mqttCameras, cam)
		case axisEventModeListenWebSocket, axisEventModeDisabled:
			// The agent keeps a connection of its own, or no events are wanted.
		}
	}

	if len(wsCameras) > 0 && ctx.Err() == nil {
		eventBudget := b.budget.withhold(b.unspentPTZReserve())
		for i, cam := range wsCameras {
			camCtx, camCfg, ok := eventBudget.cameraWindow(ctx, cam.cfg, max(fleetCamerasLeft-i, len(wsCameras)-i))
			if !ok {
				cam.eventsSkipped = true
				continue
			}
			wsPath := axisEventsWSPath(cam.cfg.EventSources)
			authHeader := cam.client.BuildWebSocketAuthHeader(camCtx, wsPath)
			evts, epRes := collectAxisEvents(
				camCtx,
				axisEventsURL(cam.cfg),
				authHeader,
				axisWebSocketTopicFilters(cam.cfg.EventTopicFilters, cam.details.DeviceInfo),
				camCfg.ParsedTimeout(cam.client.Timeout()),
				cam.cfg.InsecureSkipVerify,
			)
			cam.details.Endpoints = append(cam.details.Endpoints, epRes)
			cam.events = append(cam.events, evts...)
		}
	}

	if len(mqttCameras) > 0 {
		if err := b.reconcileMQTTBatch(mqttCameras); err != nil {
			return nil, err
		}
	}

	return cameras, nil
}

func (b *batchHTTPExecutor) collectBasicDeviceInfoBatch(cameras []*fleetCameraState) error {
	specs := make([]batchCallSpec, 0, len(cameras))
	for i, cam := range cameras {
		if cam.client == nil {
			continue
		}
		specs = append(specs, batchCallSpec{
			camIdx: i,
			req: sdk.HTTPRequest{
				Method:  http.MethodPost,
				URL:     cam.client.base.URL(axisBasicDeviceInfoPath),
				Headers: map[string]string{"Content-Type": "application/json"},
				Body:    basicDeviceInfoAllPropsBody,
			},
		})
	}
	results, err := b.execute(cameras, specs)
	if err != nil {
		return err
	}

	var unrestrictedSpecs []batchCallSpec
	for i, spec := range specs {
		cam := cameras[spec.camIdx]
		ep := cam.toEndpointResult(axisBasicDeviceInfoPath, results[i])
		if ep.Error == "" && ep.Status == http.StatusOK {
			if props, ok := parseBasicDeviceInfoJSON(ep.Body); ok {
				ep.KVCount = len(props)
				ep.KVSample = sampleKeys(props, 8)
				trimmed := trimBody(ep)
				cam.basicRes = &trimmed
				cam.deviceInfo = props
				cam.gotJSONBasic = true
				continue
			}
		}
		trimmed := trimBody(ep)
		cam.basicRes = &trimmed
		if ep.Error == "" && (ep.Status == http.StatusUnauthorized || ep.Status == http.StatusForbidden || ep.Status == http.StatusOK) {
			unrestrictedSpecs = append(unrestrictedSpecs, batchCallSpec{
				camIdx: spec.camIdx,
				req: sdk.HTTPRequest{
					Method:  http.MethodPost,
					URL:     cam.client.base.URL(axisBasicDeviceInfoPath),
					Headers: map[string]string{"Content-Type": "application/json"},
					Body:    basicDeviceInfoUnrestrictedPropsBody,
				},
			})
		}
	}

	if len(unrestrictedSpecs) > 0 {
		uResults, err := b.execute(cameras, unrestrictedSpecs)
		if err != nil {
			return err
		}
		for i, spec := range unrestrictedSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(axisBasicDeviceInfoPath, uResults[i])
			if ep.Error == "" && ep.Status == http.StatusOK {
				if props, ok := parseBasicDeviceInfoJSON(ep.Body); ok {
					ep.KVCount = len(props)
					ep.KVSample = sampleKeys(props, 8)
					trimmed := trimBody(ep)
					cam.basicRes = &trimmed
					cam.deviceInfo = props
					cam.gotJSONBasic = true
				}
			}
		}
	}

	// Legacy GET fallbacks only for cameras that still lack usable deviceInfo.
	legacyPaths := []string{
		axisBasicDeviceInfoPath,
		"/axis-cgi/basicdeviceinfo.cgi?method=getAllProperties",
	}
	for _, path := range legacyPaths {
		var legacySpecs []batchCallSpec
		for i, cam := range cameras {
			if cam.client == nil || len(cam.deviceInfo) > 0 {
				continue
			}
			// Skip legacy GET probes if the camera already had a transport failure.
			if cam.basicRes != nil && cam.basicRes.Error != "" {
				continue
			}
			legacySpecs = append(legacySpecs, batchCallSpec{
				camIdx: i,
				req: sdk.HTTPRequest{
					Method: http.MethodGet,
					URL:    cam.client.base.URL(path),
				},
			})
		}
		if len(legacySpecs) == 0 {
			continue
		}
		lResults, err := b.execute(cameras, legacySpecs)
		if err != nil {
			return err
		}
		for i, spec := range legacySpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(path, lResults[i])
			if ep.Error == "" && ep.Status == http.StatusOK {
				if props, ok := parseBasicDeviceInfoJSON(ep.Body); ok {
					ep.KVCount = len(props)
					ep.KVSample = sampleKeys(props, 8)
					trimmed := trimBody(ep)
					cam.basicRes = &trimmed
					cam.deviceInfo = props
					continue
				}
				if kv, parseErr := axisref.ParseKeyValueBody(ep.Body); parseErr == nil && len(kv) > 0 {
					ep.KVCount = len(kv)
					ep.KVSample = sampleKeys(kv, 8)
					trimmed := trimBody(ep)
					cam.basicRes = &trimmed
					cam.deviceInfo = kv
					continue
				}
			}
		}
	}

	// param.cgi enrichment (for JSON-identified cameras) and final fallback (for unidentified cameras without transport errors).
	var paramSpecs []batchCallSpec
	for i, cam := range cameras {
		if cam.client == nil {
			continue
		}
		if cam.gotJSONBasic || (len(cam.deviceInfo) == 0 && (cam.basicRes == nil || cam.basicRes.Error == "")) {
			paramSpecs = append(paramSpecs, batchCallSpec{
				camIdx: i,
				req: sdk.HTTPRequest{
					Method: http.MethodGet,
					URL:    cam.client.base.URL(axisParamDeviceInfoPath),
				},
			})
		}
	}
	if len(paramSpecs) > 0 {
		pResults, err := b.execute(cameras, paramSpecs)
		if err != nil {
			return err
		}
		for i, spec := range paramSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(axisParamDeviceInfoPath, pResults[i])
			if ep.Error == "" && ep.Status == http.StatusOK {
				if kv, parseErr := axisref.ParseKeyValueBody(ep.Body); parseErr == nil && len(kv) > 0 {
					normalized := normalizeParamDeviceInfo(kv)
					ep.KVCount = len(kv)
					ep.KVSample = sampleKeys(kv, 8)
					if len(cam.deviceInfo) > 0 {
						cam.deviceInfo = mergeDeviceInfo(cam.deviceInfo, normalized)
						cam.details.Endpoints = append(cam.details.Endpoints, *cam.basicRes, trimBody(ep))
						cam.basicRes = nil
					} else {
						cam.deviceInfo = normalized
						cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
						cam.basicRes = nil
					}
					continue
				}
			}
		}
	}

	for _, cam := range cameras {
		if len(cam.deviceInfo) > 0 {
			cam.details.DeviceInfo = cam.deviceInfo
			if cam.basicRes != nil {
				cam.details.Endpoints = append(cam.details.Endpoints, *cam.basicRes)
			}
		} else if cam.basicRes != nil {
			cam.details.Endpoints = append(cam.details.Endpoints, markDeviceInfoUnusable(*cam.basicRes))
		}
	}
	return nil
}

func (b *batchHTTPExecutor) collectAPIDiscoveryBatch(cameras []*fleetCameraState) error {
	specs := make([]batchCallSpec, 0, len(cameras))
	for i, cam := range cameras {
		if cam.client == nil || len(cam.deviceInfo) == 0 {
			continue
		}
		specs = append(specs, batchCallSpec{
			camIdx: i,
			req: sdk.HTTPRequest{
				Method:  http.MethodPost,
				URL:     cam.client.base.URL(axisAPIDiscoveryPath),
				Headers: map[string]string{"Content-Type": "application/json"},
				Body:    apiDiscoveryListBody,
			},
		})
	}
	if len(specs) == 0 {
		return nil
	}
	results, err := b.execute(cameras, specs)
	if err != nil {
		return err
	}

	var fallbackSpecs []batchCallSpec
	for i, spec := range specs {
		cam := cameras[spec.camIdx]
		ep := cam.toEndpointResult(axisAPIDiscoveryPath, results[i])
		if ep.Error == "" && (ep.Status == http.StatusBadRequest || ep.Status == http.StatusMethodNotAllowed || ep.Status == http.StatusNotFound) {
			fallbackSpecs = append(fallbackSpecs, batchCallSpec{
				camIdx: spec.camIdx,
				req: sdk.HTTPRequest{
					Method: http.MethodGet,
					URL:    cam.client.base.URL(axisAPIDiscoveryPath),
				},
			})
			continue
		}
		applyAPIDiscoveryEndpoint(cam, ep)
	}

	if len(fallbackSpecs) > 0 {
		fResults, err := b.execute(cameras, fallbackSpecs)
		if err != nil {
			return err
		}
		for i, spec := range fallbackSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(axisAPIDiscoveryPath, fResults[i])
			applyAPIDiscoveryEndpoint(cam, ep)
		}
	}
	return nil
}

func applyAPIDiscoveryEndpoint(cam *fleetCameraState, ep EndpointResult) {
	if ep.Status != http.StatusOK || ep.Error != "" {
		cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
		return
	}
	payload, err := normalizeAPIDiscoveryPayload([]byte(ep.Body))
	if err != nil {
		ep.Error = "invalid JSON: " + err.Error()
		cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
		return
	}
	if apis, ok := payload["apis"].(map[string]string); ok {
		ep.KVCount = len(apis)
	} else {
		ep.KVCount = len(payload)
	}
	cam.details.DiscoveredAPIs = payload
	cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
}

func (b *batchHTTPExecutor) collectStreamInfoBatch(cameras []*fleetCameraState) error {
	specs := make([]batchCallSpec, 0, len(cameras))
	for i, cam := range cameras {
		if cam.client == nil || len(cam.deviceInfo) == 0 || !cam.cfg.DiscoverStreams {
			continue
		}
		specs = append(specs, batchCallSpec{
			camIdx: i,
			req: sdk.HTTPRequest{
				Method:  http.MethodPost,
				URL:     cam.client.base.URL(axisStreamProfilePath),
				Headers: map[string]string{"Content-Type": "application/json"},
				Body:    streamProfileListBody,
			},
		})
	}
	if len(specs) == 0 {
		return nil
	}

	results, err := b.execute(cameras, specs)
	if err != nil {
		return err
	}

	var fallbackCameras []int
	for i, spec := range specs {
		cam := cameras[spec.camIdx]
		ep := cam.toEndpointResult(axisStreamProfilePath, results[i])
		if ep.Error != "" {
			cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
			cam.streamResolved = true
			continue
		}
		if ep.Status == http.StatusUnauthorized || ep.Status == http.StatusForbidden {
			cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
			cam.streamAuthFail = true
			cam.streamResolved = true
			continue
		}
		if ep.Status == http.StatusOK {
			if profiles, ok, parseErr := parseStreamProfileJSON(ep.Body); parseErr == nil && ok {
				ep.KVCount = len(profiles)
				cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
				cam.setStreamProfiles(profiles)
				continue
			}
		}
		fallbackCameras = append(fallbackCameras, spec.camIdx)
	}

	// Legacy GET fallbacks only for cameras whose JSON streamprofile POST did not succeed.
	lastFallbackEP := make(map[int]EndpointResult, len(fallbackCameras))
	for _, path := range []string{axisStreamProfileListPath, axisParamStreamPath} {
		var fbSpecs []batchCallSpec
		for _, camIdx := range fallbackCameras {
			cam := cameras[camIdx]
			if cam.streamResolved {
				continue
			}
			fbSpecs = append(fbSpecs, batchCallSpec{
				camIdx: camIdx,
				req: sdk.HTTPRequest{
					Method: http.MethodGet,
					URL:    cam.client.base.URL(path),
				},
			})
		}
		if len(fbSpecs) == 0 {
			continue
		}
		fbResults, err := b.execute(cameras, fbSpecs)
		if err != nil {
			return err
		}
		for i, spec := range fbSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(path, fbResults[i])
			lastFallbackEP[spec.camIdx] = ep
			if ep.Error != "" {
				cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
				cam.streamResolved = true
				continue
			}
			if ep.Status == http.StatusUnauthorized || ep.Status == http.StatusForbidden {
				cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
				cam.streamAuthFail = true
				cam.streamResolved = true
				continue
			}
			if ep.Status == http.StatusOK {
				if profiles, ok := parseStreamProfileKeyValue(ep.Body); ok {
					ep.KVCount = len(profiles)
					cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
					cam.setStreamProfiles(profiles)
					continue
				}
				ep.Error = "the camera returned an unreadable stream profile list"
				lastFallbackEP[spec.camIdx] = ep
			}
		}
	}
	for _, camIdx := range fallbackCameras {
		cam := cameras[camIdx]
		if !cam.streamResolved {
			if ep, ok := lastFallbackEP[camIdx]; ok {
				cam.details.Endpoints = append(cam.details.Endpoints, trimBody(ep))
			}
			cam.streamResolved = true
		}
	}
	return nil
}

func buildStreamsFromProfiles(
	profiles []axisref.StreamProfile,
	rtspHost, authMode, credentialReferenceID string,
) []StreamInfo {
	streams := make([]StreamInfo, 0, len(profiles))
	for _, profile := range profiles {
		streams = append(streams, newStreamInfo(profile, rtspHost, authMode, credentialReferenceID, "streamprofile.cgi"))
	}
	return streams
}

func newStreamInfo(profile axisref.StreamProfile, rtspHost, authMode, credentialReferenceID, source string) StreamInfo {
	return StreamInfo{
		ID:                    axisStreamProfileID(profile),
		Protocol:              "rtsp",
		URL:                   buildRTSPURL(rtspHost, profile.Parameters),
		AuthMode:              authMode,
		CredentialReferenceID: strings.TrimSpace(credentialReferenceID),
		Source:                source,
	}
}

// collectDefaultStreamsBatch gives the cameras that confirmed an empty stream
// profile list their default streams. A camera or batch that does not answer
// the size request keeps the full size stream alone.
func (b *batchHTTPExecutor) collectDefaultStreamsBatch(cameras []*fleetCameraState) {
	var specs []batchCallSpec
	for i, cam := range cameras {
		if !cam.noStreamProfiles {
			continue
		}
		cam.setDefaultStreams(EndpointResult{})
		specs = append(specs, batchCallSpec{
			camIdx: i,
			req:    sdk.HTTPRequest{Method: http.MethodGet, URL: cam.client.base.URL(axisParamImageSizePath)},
		})
	}
	if len(specs) == 0 {
		return
	}
	results, err := b.execute(cameras, specs)
	if err != nil {
		return
	}
	for i, spec := range specs {
		cam := cameras[spec.camIdx]
		cam.setDefaultStreams(cam.toEndpointResult(axisParamImageSizePath, results[i]))
	}
}

func (cam *fleetCameraState) setDefaultStreams(sizes EndpointResult) {
	cam.streams = buildDefaultStreams(sizes, axisRTSPHost(cam.cfg), cam.details.StreamAuthMode, cam.details.CredentialRefID)
	cam.details.Streams = cam.streams
}

func (cam *fleetCameraState) setStreamProfiles(profiles []axisref.StreamProfile) {
	cam.noStreamProfiles = len(profiles) == 0
	cam.streams = buildStreamsFromProfiles(profiles, axisRTSPHost(cam.cfg), cam.details.StreamAuthMode, cam.details.CredentialRefID)
	cam.details.Streams = cam.streams
	cam.streamResolved = true
}

func (b *batchHTTPExecutor) reconcileMQTTBatch(cameras []*fleetCameraState) error {
	// Step 1: Read current MQTT client status for all identified cameras on this page.
	statusSpecs := make([]batchCallSpec, 0, len(cameras))
	anyManaged := false
	for i, cam := range cameras {
		if cam.client == nil || len(cam.deviceInfo) == 0 {
			continue
		}
		if cam.cfg.ManageCameraMQTTConfig && strings.TrimSpace(cam.cfg.MQTTBrokerHost) == "" {
			cam.mqttStatus.Warning = "mqtt_broker_host is required when manage_camera_mqtt_config is enabled"
			continue
		}
		if cam.cfg.ManageCameraMQTTConfig {
			anyManaged = true
		}
		statusSpecs = append(statusSpecs, batchCallSpec{
			camIdx: i,
			req: sdk.HTTPRequest{
				Method:  http.MethodPost,
				URL:     cam.client.base.URL(axisMQTTClientPath),
				Headers: map[string]string{"Content-Type": "application/json"},
				Body:    mqttGetClientStatusBody,
			},
		})
	}
	if len(statusSpecs) == 0 {
		return nil
	}

	statusResults, err := b.execute(cameras, statusSpecs)
	if err != nil {
		return err
	}

	var configSpecs []batchCallSpec
	for i, spec := range statusSpecs {
		cam := cameras[spec.camIdx]
		ep := cam.toEndpointResult(axisMQTTClientPath, statusResults[i])
		if ep.Error != "" {
			cam.mqttStatus.Error = ep.Error
			continue
		}
		if isMQTTUnsupportedStatus(ep.Status) {
			cam.mqttStatus.Unsupported = true
			cam.mqttStatus.State = "unsupported"
			cam.mqttStatus.Warning = fmt.Sprintf("camera firmware does not support %s (HTTP %d)", axisMQTTClientPath, ep.Status)
			continue
		}
		if ep.Status != http.StatusOK {
			cam.mqttStatus.Error = fmt.Sprintf("%s: HTTP %d", axisMQTTClientPath, ep.Status)
			continue
		}
		parsed, apiErr, ok := parseMQTTClientStatusJSON(ep.Body)
		if !ok {
			if apiErr != "" {
				cam.mqttStatus.Error = sanitizeAxisSecretText(apiErr, cam.cfg.Password, cam.cfg.MQTTPassword)
			} else {
				cam.mqttStatus.Error = "unreadable MQTT client status response"
			}
			continue
		}
		cam.mqttStatus.Supported = true
		cam.mqttStatus.State = parsed.State
		if cam.mqttStatus.State == "" {
			cam.mqttStatus.State = "unknown"
		}
		cam.mqttStatus.ConnectionStatus = parsed.ConnectionStatus
		cam.mqttParsed = parsed

		if cam.cfg.ManageCameraMQTTConfig {
			camID := cam.cameraIDForMQTT()
			if sanitizeMQTTSegment(camID) == "" {
				cam.mqttStatus.Warning = axisMQTTMissingIdentityWarning
				continue
			}
			if needsMQTTClientConfigure(parsed, cam.cfg, camID) {
				body, buildErr := buildMQTTConfigureClientBody(cam.cfg, camID)
				if buildErr != nil {
					cam.mqttStatus.Error = "failed to build MQTT configureClient request"
					continue
				}
				cam.mqttNeedAct = true
				configSpecs = append(configSpecs, batchCallSpec{
					camIdx: spec.camIdx,
					req: sdk.HTTPRequest{
						Method:  http.MethodPost,
						URL:     cam.client.base.URL(axisMQTTClientPath),
						Headers: map[string]string{"Content-Type": "application/json"},
						Body:    body,
					},
				})
			} else if cam.mqttStatus.State != "active" {
				cam.mqttNeedAct = true
			}
		}
	}

	if !anyManaged {
		return nil
	}

	// Step 2: Reconcile drifted client configs in one batch.
	if len(configSpecs) > 0 {
		cfgResults, err := b.execute(cameras, configSpecs)
		if err != nil {
			return err
		}
		for i, spec := range configSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(axisMQTTClientPath, cfgResults[i])
			if ep.Error != "" {
				cam.mqttStatus.Error = ep.Error
				cam.mqttNeedAct = false
				continue
			}
			if isMQTTUnsupportedStatus(ep.Status) {
				cam.mqttStatus.Unsupported = true
				cam.mqttStatus.State = "unsupported"
				cam.mqttStatus.Warning = fmt.Sprintf("camera firmware does not support MQTT configureClient (HTTP %d)", ep.Status)
				cam.mqttNeedAct = false
				continue
			}
			if ep.Status != http.StatusOK {
				cam.mqttStatus.Error = fmt.Sprintf("configureClient: HTTP %d", ep.Status)
				cam.mqttNeedAct = false
				continue
			}
			if errMsg := vapixMutationError(ep.Body, "configureClient"); errMsg != "" {
				cam.mqttStatus.Error = sanitizeAxisSecretText(errMsg, cam.cfg.Password, cam.cfg.MQTTPassword)
				cam.mqttNeedAct = false
				continue
			}
			cam.mqttStatus.Reconciled = true
		}
	}

	// Step 3: Activate clients that are not yet active (or were just reconfigured).
	var activateSpecs []batchCallSpec
	for i, cam := range cameras {
		if cam.mqttNeedAct && cam.mqttStatus.Error == "" && !cam.mqttStatus.Unsupported {
			activateSpecs = append(activateSpecs, batchCallSpec{
				camIdx: i,
				req: sdk.HTTPRequest{
					Method:  http.MethodPost,
					URL:     cam.client.base.URL(axisMQTTClientPath),
					Headers: map[string]string{"Content-Type": "application/json"},
					Body:    mqttActivateClientBody,
				},
			})
		}
	}
	if len(activateSpecs) > 0 {
		actResults, err := b.execute(cameras, activateSpecs)
		if err != nil {
			return err
		}
		for i, spec := range activateSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(axisMQTTClientPath, actResults[i])
			if ep.Error != "" {
				cam.mqttStatus.Error = ep.Error
				continue
			}
			if isMQTTUnsupportedStatus(ep.Status) {
				cam.mqttStatus.Unsupported = true
				cam.mqttStatus.State = "unsupported"
				cam.mqttStatus.Warning = fmt.Sprintf("camera firmware does not support MQTT activateClient (HTTP %d)", ep.Status)
				continue
			}
			if ep.Status != http.StatusOK {
				cam.mqttStatus.Error = fmt.Sprintf("activateClient: HTTP %d", ep.Status)
				continue
			}
			if errMsg := vapixMutationError(ep.Body, "activateClient"); errMsg != "" {
				cam.mqttStatus.Error = sanitizeAxisSecretText(errMsg, cam.cfg.Password, cam.cfg.MQTTPassword)
				continue
			}
			cam.mqttStatus.State = "active"
			cam.mqttStatus.Reconciled = true
		}
	}

	// Step 4: Inspect event publication configs for all healthy MQTT-capable managed cameras.
	var evtGetSpecs []batchCallSpec
	for i, cam := range cameras {
		if cam.cfg.ManageCameraMQTTConfig && strings.TrimSpace(cam.cfg.MQTTBrokerHost) != "" &&
			cam.mqttStatus.Supported && !cam.mqttStatus.Unsupported && cam.mqttStatus.Error == "" &&
			sanitizeMQTTSegment(cam.cameraIDForMQTT()) != "" {
			evtGetSpecs = append(evtGetSpecs, batchCallSpec{
				camIdx: i,
				req: sdk.HTTPRequest{
					Method:  http.MethodPost,
					URL:     cam.client.base.URL(axisMQTTEventPath),
					Headers: map[string]string{"Content-Type": "application/json"},
					Body:    mqttGetEventConfigBody,
				},
			})
		}
	}
	if len(evtGetSpecs) == 0 {
		return nil
	}
	evtGetResults, err := b.execute(cameras, evtGetSpecs)
	if err != nil {
		return err
	}

	var evtSetSpecs []batchCallSpec
	for i, spec := range evtGetSpecs {
		cam := cameras[spec.camIdx]
		ep := cam.toEndpointResult(axisMQTTEventPath, evtGetResults[i])
		if ep.Error != "" {
			cam.mqttStatus.Warning = "mqtt event config check failed: " + ep.Error
			continue
		}
		if isMQTTUnsupportedStatus(ep.Status) {
			cam.mqttStatus.Warning = fmt.Sprintf("camera firmware does not support %s (HTTP %d)", axisMQTTEventPath, ep.Status)
			continue
		}
		curEvt, readErr := mqttEventConfigReadError(ep.Status, ep.Body)
		if readErr != "" {
			cam.mqttStatus.Warning = sanitizeAxisSecretText(readErr, cam.cfg.Password, cam.cfg.MQTTPassword)
			continue
		}
		camID := cam.cameraIDForMQTT()
		if needsMQTTEventConfigure(curEvt, cam.cfg, camID) {
			body, buildErr := buildMQTTConfigureEventBody(cam.cfg, camID)
			if buildErr != nil {
				cam.mqttStatus.Error = "failed to build MQTT configureEventPublication request"
				continue
			}
			evtSetSpecs = append(evtSetSpecs, batchCallSpec{
				camIdx: spec.camIdx,
				req: sdk.HTTPRequest{
					Method:  http.MethodPost,
					URL:     cam.client.base.URL(axisMQTTEventPath),
					Headers: map[string]string{"Content-Type": "application/json"},
					Body:    body,
				},
			})
		}
	}

	// Step 5: Reconcile drifted event publication configs in one batch.
	if len(evtSetSpecs) > 0 {
		evtSetResults, err := b.execute(cameras, evtSetSpecs)
		if err != nil {
			return err
		}
		for i, spec := range evtSetSpecs {
			cam := cameras[spec.camIdx]
			ep := cam.toEndpointResult(axisMQTTEventPath, evtSetResults[i])
			if ep.Error != "" {
				cam.mqttStatus.Error = ep.Error
				continue
			}
			if isMQTTUnsupportedStatus(ep.Status) {
				cam.mqttStatus.Warning = fmt.Sprintf("camera firmware does not support MQTT event publication (HTTP %d)", ep.Status)
				continue
			}
			if ep.Status != http.StatusOK {
				cam.mqttStatus.Error = fmt.Sprintf("configureEventPublication: HTTP %d", ep.Status)
				continue
			}
			if errMsg := vapixMutationError(ep.Body, "configureEventPublication"); errMsg != "" {
				cam.mqttStatus.Error = sanitizeAxisSecretText(errMsg, cam.cfg.Password, cam.cfg.MQTTPassword)
				continue
			}
			cam.mqttStatus.EventReconciled = true
		}
	}

	return nil
}

func sanitizeCameraSecretText(msg string, baseCfg, camCfg Config) string {
	msg = sanitizeAxisSecretText(msg, camCfg.Password, camCfg.MQTTPassword)
	return sanitizeAxisSecretText(msg, baseCfg.Password, baseCfg.MQTTPassword)
}

func runResolvedSingleCameraCheck(ctx context.Context, baseCfg Config, target axisTarget, omitAddresses bool) (*sdk.Result, error) {
	resolvedCfg, err := resolveTargetConfig(baseCfg, target)
	if err != nil {
		return sdk.Unknown("configuration error: " + sanitizeAxisSecretText(err.Error(), baseCfg.Password, baseCfg.MQTTPassword)), nil
	}
	return runSingleCameraCheck(ctx, resolvedCfg, omitAddresses)
}

// runFleetOrSingleCheck resolves targets via get_target_page (falling back
// cleanly to inline serviceradar.plugin_inputs.v1 or flat host config on older
// agents), polls pages concurrently with http_request_batch, and streams
// descriptors via emit_inventory_batch.
func runFleetOrSingleCheck(ctx context.Context, raw []byte, baseCfg Config, inlineBatch axisTargetBatch, omitAddresses bool) (*sdk.Result, error) {
	layout := inspectPluginInputsLayout(raw)
	pageSize, _ := effectiveFleetBatchSettings(baseCfg)
	if !layout.isEnvelope {
		if len(inlineBatch.Targets) == 0 {
			return sdk.Unknown("configuration error: host is required"), nil
		}
		if len(inlineBatch.Targets) == 1 {
			return runResolvedSingleCameraCheck(ctx, baseCfg, inlineBatch.Targets[0], omitAddresses)
		}
		return runMultiCameraSweep(ctx, baseCfg, inlineTargetPager(inlineBatch.Targets, pageSize), false, omitAddresses)
	}

	// Attempt paginated target discovery via env.get_target_page.
	pager := newHostTargetPager(layout, pageSize, baseCfg)
	firstPage, usedTargetPages, err := pager.firstPage()
	if err != nil {
		if errors.Is(err, errHostABIUnsupported) {
			if layout.hasPaginated && !layout.paginatedEmpty {
				return sdk.Unknown("configuration error: " + errPaginatedTargetsMissing.Error()), nil
			}
			// Transparent fallback to inline serviceradar.plugin_inputs.v1 items.
			if len(inlineBatch.Targets) == 0 {
				return sdk.Unknown("configuration error: host is required"), nil
			}
			if len(inlineBatch.Targets) == 1 {
				return runResolvedSingleCameraCheck(ctx, baseCfg, inlineBatch.Targets[0], omitAddresses)
			}
			return runMultiCameraSweep(ctx, baseCfg, inlineTargetPager(inlineBatch.Targets, pageSize), false, omitAddresses)
		}
		return sdk.Unknown("configuration error: " + err.Error()), nil
	}

	if usedTargetPages {
		// If the host store returned 0 targets and the envelope didn't advertise
		// paginated delivery, fall back to template/inline host if present.
		if firstPage.Total == 0 && !layout.hasPaginated && len(inlineBatch.Targets) > 0 {
			if len(inlineBatch.Targets) == 1 {
				return runResolvedSingleCameraCheck(ctx, baseCfg, inlineBatch.Targets[0], omitAddresses)
			}
			return runMultiCameraSweep(ctx, baseCfg, inlineTargetPager(inlineBatch.Targets, pageSize), false, omitAddresses)
		}
		if len(firstPage.Targets) == 0 && !firstPage.HasMore {
			return sdk.Unknown("configuration error: host is required"), nil
		}
		if len(firstPage.Targets) == 1 && !firstPage.HasMore {
			return runResolvedSingleCameraCheck(ctx, baseCfg, firstPage.Targets[0], omitAddresses)
		}
		return runMultiCameraSweep(ctx, baseCfg, pager.resumeFrom(firstPage), true, omitAddresses)
	}

	if len(inlineBatch.Targets) == 0 {
		return sdk.Unknown("configuration error: host is required"), nil
	}
	if len(inlineBatch.Targets) == 1 {
		return runResolvedSingleCameraCheck(ctx, baseCfg, inlineBatch.Targets[0], omitAddresses)
	}
	return runMultiCameraSweep(ctx, baseCfg, inlineTargetPager(inlineBatch.Targets, pageSize), false, omitAddresses)
}

type targetPageSlice struct {
	Targets []axisTarget
	Total   int
	HasMore bool
}

type targetPageIterator interface {
	Next() (targetPageSlice, bool, error)
}

type inlinePager struct {
	targets  []axisTarget
	pageSize int
	offset   int
}

func inlineTargetPager(targets []axisTarget, pageSize int) targetPageIterator {
	if pageSize <= 0 {
		pageSize = axisDefaultTargetPageSize
	}
	return &inlinePager{targets: targets, pageSize: pageSize}
}

func (p *inlinePager) Next() (targetPageSlice, bool, error) {
	if p.offset >= len(p.targets) {
		return targetPageSlice{}, false, nil
	}
	end := p.offset + p.pageSize
	if end > len(p.targets) {
		end = len(p.targets)
	}
	chunk := p.targets[p.offset:end]
	p.offset = end
	return targetPageSlice{
		Targets: chunk,
		Total:   len(p.targets),
		HasMore: p.offset < len(p.targets),
	}, true, nil
}

type hostTargetPager struct {
	inputNames []string
	inputIdx   int
	cursor     string
	pageSize   int
	buf        []byte
	seen       map[string]struct{}
	primed     *targetPageSlice
	exhausted  bool
	// inputCounts is each input's target count, as the host reports it once
	// the input is read and as the envelope announces it before.
	inputCounts []int
	// skipped counts the items read that were not new targets.
	skipped int
	// baseCfg resolves each target's HTTP endpoint, which deduplicates targets.
	baseCfg Config
}

func newHostTargetPager(layout parsedInputLayout, pageSize int, baseCfg Config) *hostTargetPager {
	names := []string{""}
	counts := []int{0}
	if !layout.allInputsDevice && len(layout.deviceInputNames) > 0 {
		names = layout.deviceInputNames
		counts = append([]int(nil), layout.deviceInputCounts...)
	}
	return &hostTargetPager{
		inputNames:  names,
		inputCounts: counts,
		pageSize:    clampTargetPageSize(pageSize),
		seen:        make(map[string]struct{}),
		baseCfg:     baseCfg,
	}
}

func (p *hostTargetPager) fetchNextRawPage() (targetPageSlice, bool, error) {
	for p.inputIdx < len(p.inputNames) {
		inputIdx := p.inputIdx
		resp, nextBuf, _, err := fetchTargetPage(p.cursor, p.pageSize, p.inputNames[inputIdx], p.buf)
		p.buf = nextBuf
		if err != nil {
			return targetPageSlice{}, false, err
		}
		p.inputCounts[inputIdx] = resp.Total

		targets := make([]axisTarget, 0, len(resp.Items))
		for _, item := range resp.Items {
			target := item.toTarget()
			if target.Host == "" {
				continue
			}
			key := strings.ToLower(axisTargetEndpoint(p.baseCfg, target))
			if _, dup := p.seen[key]; dup {
				continue
			}
			p.seen[key] = struct{}{}
			targets = append(targets, target)
		}
		p.skipped += len(resp.Items) - len(targets)

		hasMoreInInput := resp.HasMore
		if hasMoreInInput {
			if resp.NextCursor == "" || resp.NextCursor == p.cursor {
				return targetPageSlice{}, false, fmt.Errorf("target page cursor did not advance")
			}
			p.cursor = resp.NextCursor
		} else {
			p.inputIdx++
			p.cursor = ""
		}

		hasMoreOverall := hasMoreInInput || p.laterInputsHaveTargets()
		if len(targets) == 0 && hasMoreOverall {
			continue
		}
		return targetPageSlice{
			Targets: targets,
			Total:   p.expectedTargets(),
			HasMore: hasMoreOverall,
		}, true, nil
	}
	p.exhausted = true
	return targetPageSlice{}, false, nil
}

// laterInputsHaveTargets is whether an input not yet read may hold targets,
// which is every input except one the envelope announces as empty.
func (p *hostTargetPager) laterInputsHaveTargets() bool {
	for _, count := range p.inputCounts[p.inputIdx:] {
		if count > 0 {
			return true
		}
	}
	return false
}

// expectedTargets estimates the fleet size for event scheduling. Duplicates
// in unread pages still count until the pager encounters them.
func (p *hostTargetPager) expectedTargets() int {
	total := -p.skipped
	for _, count := range p.inputCounts {
		total += count
	}
	return total
}

func (p *hostTargetPager) firstPage() (targetPageSlice, bool, error) {
	page, ok, err := p.fetchNextRawPage()
	if err != nil {
		return targetPageSlice{}, false, err
	}
	if !ok {
		return targetPageSlice{}, true, nil
	}
	return page, true, nil
}

func (p *hostTargetPager) resumeFrom(first targetPageSlice) targetPageIterator {
	p.primed = &first
	return p
}

func (p *hostTargetPager) Next() (targetPageSlice, bool, error) {
	if p.primed != nil {
		page := *p.primed
		p.primed = nil
		if len(page.Targets) == 0 && !page.HasMore {
			p.exhausted = true
			return targetPageSlice{}, false, nil
		}
		return page, true, nil
	}
	if p.exhausted {
		return targetPageSlice{}, false, nil
	}
	return p.fetchNextRawPage()
}

// axisFleetSettingMixed reports a fleet setting whose cameras do not agree.
const axisFleetSettingMixed = "mixed"

// fleetSettings records the effective settings each polled camera used, so the
// fleet summary describes the cameras rather than the assignment template.
type fleetSettings struct {
	schemes         map[string]struct{}
	eventModes      map[string]struct{}
	collectEvents   map[string]struct{}
	discoverStreams map[string]struct{}
}

func newFleetSettings() *fleetSettings {
	return &fleetSettings{
		schemes:         map[string]struct{}{},
		eventModes:      map[string]struct{}{},
		collectEvents:   map[string]struct{}{},
		discoverStreams: map[string]struct{}{},
	}
}

func (f *fleetSettings) observe(cfg Config) {
	if scheme, err := cfg.NormalizedScheme(); err == nil {
		f.schemes[scheme] = struct{}{}
	}
	f.eventModes[effectiveEventMode(cfg)] = struct{}{}
	f.collectEvents[strconv.FormatBool(cfg.CollectEvents)] = struct{}{}
	f.discoverStreams[strconv.FormatBool(cfg.DiscoverStreams)] = struct{}{}
}

// apply writes event_mode, collect_events and discover_streams to the fleet
// metadata and returns the camera_scheme and event_mode labels. A setting the
// cameras disagree on is "mixed"; with no camera observed, the template value
// is reported.
func (f *fleetSettings) apply(meta map[string]interface{}, baseCfg Config, baseScheme string) (string, string) {
	scheme := fleetSettingValue(f.schemes, baseScheme)
	eventMode := fleetSettingValue(f.eventModes, effectiveEventMode(baseCfg))
	meta["event_mode"] = eventMode
	meta["collect_events"] = fleetSettingFlag(f.collectEvents, baseCfg.CollectEvents)
	meta["discover_streams"] = fleetSettingFlag(f.discoverStreams, baseCfg.DiscoverStreams)
	return scheme, eventMode
}

func fleetSettingValue(values map[string]struct{}, fallback string) string {
	switch len(values) {
	case 0:
		return fallback
	case 1:
		for value := range values {
			return value
		}
	}
	return axisFleetSettingMixed
}

func fleetSettingFlag(values map[string]struct{}, fallback bool) interface{} {
	switch len(values) {
	case 0:
		return fallback
	case 1:
		_, enabled := values["true"]
		return enabled
	}
	return axisFleetSettingMixed
}

// runMultiCameraSweep executes a multi-camera sweep page by page using
// http_request_batch and emit_inventory_batch, falling back cleanly to the
// legacy sequential runner when http_request_batch is unsupported.
func runMultiCameraSweep(
	ctx context.Context,
	baseCfg Config,
	pager targetPageIterator,
	usedTargetPages bool,
	omitAddresses bool,
) (*sdk.Result, error) {
	scheme, err := baseCfg.NormalizedScheme()
	if err != nil {
		return sdk.Unknown("configuration error: " + err.Error()), nil
	}

	baseEventMode := effectiveEventMode(baseCfg)
	executor := newBatchHTTPExecutor(baseCfg)
	settings := newFleetSettings()

	fleetDetails := ResultDetails{
		StreamAuthMode: normalizeStreamAuthMode(
			baseCfg.StreamAuthMode,
			baseCfg.PasswordSecretRef,
		),
		CredentialRefID: strings.TrimSpace(baseCfg.PasswordSecretRef),
		Metadata: map[string]interface{}{
			"plugin":          "axis-camera",
			"multi_camera":    true,
			"auth_configured": baseCfg.Username != "" || baseCfg.Password != "",
		},
	}

	var (
		totalCameras          int
		okCount               int
		warnCount             int
		failedCount           int
		totalStreamCount      int
		pageCount             int
		inventory             fleetInventory
		anyAuthConfigured     = baseCfg.Username != "" || baseCfg.Password != ""
		anyMQTTPush           bool
		mqttActiveCount       int
		mqttConnectedCount    int
		mqttDisconnectedCount int
		mqttReconciledCount   int
		mqttUnsupportedCount  int
		mqttErrorCount        int
		firstErr              string
		warnings              []string
	)
	noteFailure := func(host, msg string, camCfg Config) {
		msg = sanitizeCameraSecretText(msg, baseCfg, camCfg)
		if firstErr == "" && msg != "" {
			firstErr = host + ": " + msg
		}
	}
	noteWarning := func(host, msg string, camCfg Config) {
		msg = sanitizeCameraSecretText(msg, baseCfg, camCfg)
		if msg == "" || len(warnings) >= axisMaxSummaryWarnings {
			return
		}
		warnings = append(warnings, host+": "+msg)
	}

	for {
		page, ok, pageErr := pager.Next()
		if pageErr != nil {
			return sdk.Unknown("target pagination error: " + sanitizeAxisSecretText(pageErr.Error(), baseCfg.Password, baseCfg.MQTTPassword)), nil
		}
		if !ok {
			break
		}
		if len(page.Targets) == 0 {
			continue
		}

		if pageCount > 0 {
			runtime.GC()
		}
		pageCount++

		fleetCamerasLeft := max(page.Total-totalCameras, len(page.Targets))
		cameras, batchErr := executor.pollPage(ctx, page.Targets, baseEventMode, fleetCamerasLeft)
		if batchErr != nil {
			if errors.Is(batchErr, errHostABIUnsupported) && pageCount == 1 {
				// Host does not grant http_request_batch: drain remaining targets and
				// delegate to the legacy sequential runner (preserving axisFleetBudget).
				allTargets := append([]axisTarget(nil), page.Targets...)
				for {
					more, hasMore, mErr := pager.Next()
					if mErr != nil {
						return sdk.Unknown("target pagination error: " + sanitizeAxisSecretText(mErr.Error(), baseCfg.Password, baseCfg.MQTTPassword)), nil
					}
					if !hasMore {
						break
					}
					allTargets = append(allTargets, more.Targets...)
				}
				return runMultiCameraCheckLegacy(ctx, baseCfg, allTargets, omitAddresses, usedTargetPages)
			}
			return sdk.Unknown("batch http error: " + sanitizeAxisSecretText(batchErr.Error(), baseCfg.Password, baseCfg.MQTTPassword)), nil
		}
		executor.collectPagePTZ(cameras, page.HasMore, fleetCamerasLeft)

		pageDescriptors := make([]CameraDescriptor, 0, len(cameras))
		var pageStreams []StreamInfo

		for _, cam := range cameras {
			totalCameras++
			if cam.clientErr == "" {
				settings.observe(cam.cfg)
			}
			if cam.clientErr != "" {
				failedCount++
				noteFailure(cam.target.Host, cam.clientErr, cam.cfg)
				noteWarning(cam.target.Host, cam.clientErr, cam.cfg)
				continue
			}

			if cam.client != nil {
				if cam.client.HasCredentials() {
					anyAuthConfigured = true
				}
				if cam.client.UsedDigestAuth() {
					cam.details.Metadata["auth_scheme"] = "digest"
				}
			}

			cam.details.Enrichment = buildEnrichment(cam.details)
			cam.details.CameraDescriptors = buildCameraDescriptors(cam.details)
			attachMQTTDescriptorMetadata(cam.details.CameraDescriptors, cam.eventMode, cam.cfg.CollectEvents, cam.mqttStatus)
			attachAxisListener(&cam.details, cam.cfg)
			noteWarning(cam.target.Host, cam.details.ListenerWarning, cam.cfg)

			healthMetrics := buildHealthMetrics(cam.details, len(cam.events))
			addMQTTHealthMetrics(healthMetrics, cam.eventMode, cam.mqttStatus)
			cam.details.Health = healthMetricSnapshot(healthMetrics)

			camStatus := deriveStatus(cam.details, healthMetrics)
			if camStatus == sdk.StatusCritical {
				cam.details.CollectionError = sanitizeCameraSecretText(
					firstCollectionError(cam.details.Endpoints),
					baseCfg,
					cam.cfg,
				)
				if cam.details.CollectionError == "" {
					cam.details.CollectionError = axisDeviceInfoUnavailable
				}
			}

			if cam.eventMode == axisEventModeMQTTPush {
				anyMQTTPush = true
				switch {
				case cam.mqttStatus.Unsupported:
					mqttUnsupportedCount++
					noteWarning(cam.target.Host, cam.mqttStatus.Warning, cam.cfg)
				case cam.mqttStatus.Error != "":
					mqttErrorCount++
					noteWarning(cam.target.Host, cam.mqttStatus.Error, cam.cfg)
				case cam.mqttStatus.Supported:
					if cam.mqttStatus.State == "active" {
						mqttActiveCount++
					}
					if cam.mqttStatus.mqttConnected() {
						mqttConnectedCount++
					} else {
						mqttDisconnectedCount++
					}
					if cam.mqttStatus.Reconciled || cam.mqttStatus.EventReconciled {
						mqttReconciledCount++
					}
					if cam.mqttStatus.Warning != "" {
						noteWarning(cam.target.Host, cam.mqttStatus.Warning, cam.cfg)
					}
				case cam.mqttStatus.Warning != "":
					noteWarning(cam.target.Host, cam.mqttStatus.Warning, cam.cfg)
				}
			}

			switch cam.details.statusWithListener(camStatus) {
			case sdk.StatusOK:
				okCount++
			case sdk.StatusWarning:
				warnCount++
			default:
				failedCount++
				noteFailure(cam.target.Host, cam.details.CollectionError, cam.cfg)
			}

			if camStatus == sdk.StatusOK || camStatus == sdk.StatusWarning {
				availability := "available"
				if camStatus == sdk.StatusWarning {
					availability = "degraded"
				}
				for _, descriptor := range cam.details.CameraDescriptors {
					descriptor.AvailabilityStatus = availability
					pageDescriptors = append(pageDescriptors, descriptor)
				}
				totalStreamCount += len(cam.details.Streams)
				pageStreams = append(pageStreams, cam.details.Streams...)
			}

			if cam.eventsSkipped {
				noteWarning(cam.target.Host, "event collection skipped: "+axisFleetBudgetExhausted, cam.cfg)
			}

			_ = emitAxisEvents(cam.events, cam.details.CameraEndpoint, axisCameraID(cam.details.DeviceInfo, cam.details.CameraEndpoint))
			emitAxisMetricTelemetry(cam.details.CameraEndpoint, healthMetrics)
		}

		// Stream descriptors per page via env.emit_inventory_batch when supported;
		// otherwise fall back to embedding them in submit_result.
		noteWarning("inventory_batch", inventory.add(&fleetDetails, pageDescriptors, pageStreams), baseCfg)
	}

	inventoryStreamed := inventory.streamed(&fleetDetails)
	if !inventoryStreamed {
		// Embedded descriptors path (legacy fallback): preserve inventory_complete invariant.
		fleetDetails.InventoryComplete = len(fleetDetails.CameraDescriptors) == totalCameras && totalCameras > 0
	}
	inventory.annotate(&fleetDetails)
	if inventory.truncated {
		noteWarning("inventory", axisEmbeddedInventoryTruncated, baseCfg)
	}

	scheme, eventMode := settings.apply(fleetDetails.Metadata, baseCfg, scheme)
	fleetDetails.Metadata["auth_configured"] = anyAuthConfigured
	fleetDetails.Metadata["camera_count"] = totalCameras
	fleetDetails.Metadata["cameras_ok"] = okCount
	fleetDetails.Metadata["cameras_warning"] = warnCount
	fleetDetails.Metadata["cameras_failed"] = failedCount
	fleetDetails.Metadata["stream_count"] = totalStreamCount
	fleetDetails.Metadata["pages_processed"] = pageCount
	fleetDetails.Metadata["batch_http_used"] = executor.usedBatchHTTP
	fleetDetails.Metadata["paginated_targets_used"] = usedTargetPages
	fleetDetails.Metadata["inventory_streamed"] = inventoryStreamed
	if anyMQTTPush {
		fleetDetails.Metadata["mqtt_active"] = mqttActiveCount
		fleetDetails.Metadata["mqtt_connected"] = mqttConnectedCount
		fleetDetails.Metadata["mqtt_disconnected"] = mqttDisconnectedCount
		fleetDetails.Metadata["mqtt_reconciled"] = mqttReconciledCount
		fleetDetails.Metadata["mqtt_unsupported"] = mqttUnsupportedCount
		fleetDetails.Metadata["mqtt_errors"] = mqttErrorCount
	}
	if len(warnings) > 0 {
		fleetDetails.Metadata["warnings"] = warnings
	}

	var fleetStatus sdk.Status
	switch {
	case totalCameras > 0 && okCount == totalCameras:
		fleetStatus = sdk.StatusOK
	case okCount+warnCount == 0:
		fleetStatus = sdk.StatusCritical
		fleetDetails.CollectionError = firstErr
	default:
		fleetStatus = sdk.StatusWarning
	}

	summary := fmt.Sprintf(
		"AXIS fleet: %d/%d cameras ok, %d streams",
		okCount,
		totalCameras,
		totalStreamCount,
	)
	if fleetStatus == sdk.StatusCritical && fleetDetails.CollectionError != "" {
		summary += " (" + fleetDetails.CollectionError + ")"
	}

	if omitAddresses {
		omitAxisStreamAddresses(&fleetDetails)
	}

	detailsJSON, err := json.Marshal(fleetDetails)
	if err != nil {
		return nil, fmt.Errorf("marshal details: %w", err)
	}

	return sdk.NewResult().
		WithStatus(fleetStatus).
		WithSummary(summary).
		WithDetails(string(detailsJSON)).
		WithLabel("camera_scheme", scheme).
		WithLabel("camera_count", strconv.Itoa(totalCameras)).
		WithLabel("event_mode", eventMode), nil
}

// runMultiCameraCheckLegacy preserves sequential polling + axisFleetBudget for
// agents that do not grant http_request_batch, while still using
// emit_inventory_batch when available and honoring event_mode.
func runMultiCameraCheckLegacy(
	ctx context.Context,
	baseCfg Config,
	targets []axisTarget,
	omitAddresses bool,
	usedTargetPages bool,
) (*sdk.Result, error) {
	scheme, err := baseCfg.NormalizedScheme()
	if err != nil {
		return sdk.Unknown("configuration error: " + err.Error()), nil
	}

	defer limitAxisResponseBuffers()()

	settings := newFleetSettings()
	fleetDetails := ResultDetails{
		Streams:           make([]StreamInfo, 0, len(targets)),
		CameraDescriptors: make([]CameraDescriptor, 0, len(targets)),
		StreamAuthMode: normalizeStreamAuthMode(
			baseCfg.StreamAuthMode,
			baseCfg.PasswordSecretRef,
		),
		CredentialRefID: strings.TrimSpace(baseCfg.PasswordSecretRef),
		Metadata: map[string]interface{}{
			"plugin":                 "axis-camera",
			"multi_camera":           true,
			"camera_count":           len(targets),
			"auth_configured":        baseCfg.Username != "" || baseCfg.Password != "",
			"batch_http_used":        false,
			"paginated_targets_used": usedTargetPages,
		},
	}

	var okCount, warnCount, totalStreamCount int
	var inventory fleetInventory
	var firstErr string
	var warnings []string
	anyAuthConfigured := baseCfg.Username != "" || baseCfg.Password != ""
	noteFailure := func(host, msg string, camCfg Config) {
		msg = sanitizeCameraSecretText(msg, baseCfg, camCfg)
		if firstErr == "" && msg != "" {
			firstErr = host + ": " + msg
		}
	}
	noteWarning := func(host, msg string, camCfg Config) {
		msg = sanitizeCameraSecretText(msg, baseCfg, camCfg)
		if msg == "" || len(warnings) >= axisMaxSummaryWarnings {
			return
		}
		warnings = append(warnings, host+": "+msg)
	}
	budget := newAxisFleetBudget()
	pageSize, _ := effectiveFleetBatchSettings(baseCfg)
	pendingDescriptors := make([]CameraDescriptor, 0, pageSize)
	var pendingStreams []StreamInfo

	flushPending := func() {
		noteWarning("inventory_batch", inventory.add(&fleetDetails, pendingDescriptors, pendingStreams), baseCfg)
		pendingDescriptors = pendingDescriptors[:0]
		pendingStreams = pendingStreams[:0]
	}

	for i, target := range targets {
		if i > 0 {
			runtime.GC()
		}
		targetCfg, resolveErr := resolveTargetConfig(baseCfg, target)
		if resolveErr != nil {
			noteFailure(target.Host, resolveErr.Error(), baseCfg)
			noteWarning(target.Host, resolveErr.Error(), baseCfg)
			continue
		}
		settings.observe(targetCfg)
		if targetCfg.Username != "" || targetCfg.Password != "" {
			anyAuthConfigured = true
		}

		camCtx, camCfg, ok := budget.cameraWindow(ctx, targetCfg, len(targets)-i)
		if !ok {
			noteFailure(target.Host, axisFleetBudgetExhausted, targetCfg)
			continue
		}
		camDetails, camEvents, camMetrics, camStatus, camErr := collectSingleCamera(camCtx, camCfg)
		if camErr != nil {
			noteFailure(target.Host, camErr.Error(), targetCfg)
			continue
		}

		noteWarning(target.Host, camDetails.ListenerWarning, targetCfg)
		switch camDetails.statusWithListener(camStatus) {
		case sdk.StatusOK:
			okCount++
		case sdk.StatusWarning:
			warnCount++
		default:
			noteFailure(target.Host, camDetails.CollectionError, targetCfg)
		}

		if camStatus == sdk.StatusOK || camStatus == sdk.StatusWarning {
			availability := "available"
			if camStatus == sdk.StatusWarning {
				availability = "degraded"
			}
			for _, descriptor := range camDetails.CameraDescriptors {
				descriptor.AvailabilityStatus = availability
				pendingDescriptors = append(pendingDescriptors, descriptor)
			}
			totalStreamCount += len(camDetails.Streams)
			pendingStreams = append(pendingStreams, camDetails.Streams...)
			if len(pendingDescriptors) >= pageSize {
				flushPending()
			}
		}

		_ = emitAxisEvents(camEvents, camDetails.CameraEndpoint, axisCameraID(camDetails.DeviceInfo, camDetails.CameraEndpoint))
		emitAxisMetricTelemetry(camDetails.CameraEndpoint, camMetrics)
	}
	flushPending()

	scheme, _ = settings.apply(fleetDetails.Metadata, baseCfg, scheme)
	fleetDetails.Metadata["auth_configured"] = anyAuthConfigured
	if inventory.streamed(&fleetDetails) {
		fleetDetails.Streams = nil
		fleetDetails.Metadata["inventory_streamed"] = true
	} else {
		fleetDetails.InventoryComplete = len(fleetDetails.CameraDescriptors) == len(targets)
	}
	inventory.annotate(&fleetDetails)
	if inventory.truncated {
		noteWarning("inventory", axisEmbeddedInventoryTruncated, baseCfg)
	}
	if len(warnings) > 0 {
		fleetDetails.Metadata["warnings"] = warnings
	}

	var fleetStatus sdk.Status
	switch {
	case okCount == len(targets):
		fleetStatus = sdk.StatusOK
	case okCount+warnCount == 0:
		fleetStatus = sdk.StatusCritical
		fleetDetails.CollectionError = firstErr
	default:
		fleetStatus = sdk.StatusWarning
	}

	summary := fmt.Sprintf(
		"AXIS fleet: %d/%d cameras ok, %d streams",
		okCount,
		len(targets),
		totalStreamCount,
	)
	if fleetStatus == sdk.StatusCritical && fleetDetails.CollectionError != "" {
		summary += " (" + fleetDetails.CollectionError + ")"
	}

	if omitAddresses {
		omitAxisStreamAddresses(&fleetDetails)
	}

	detailsJSON, err := json.Marshal(fleetDetails)
	if err != nil {
		return nil, fmt.Errorf("marshal details: %w", err)
	}

	return sdk.NewResult().
		WithStatus(fleetStatus).
		WithSummary(summary).
		WithDetails(string(detailsJSON)).
		WithLabel("camera_scheme", scheme).
		WithLabel("camera_count", strconv.Itoa(len(targets))), nil
}
