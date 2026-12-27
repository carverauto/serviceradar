package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// The camera events contract between the agent and a camera plugin
// (go/pkg/agent/camera_events.go). In event mode listen_websocket the agent
// keeps one connection to each camera open. It asks this plugin which cameras
// those are, how to log in and subscribe, and what the messages mean, in short
// runs of listen_camera_events. A run keeps nothing: what has to be remembered
// about a camera goes back to the agent in its state.
const (
	cameraEventsRequestConfigKey = "_serviceradar_camera_events_request"
	cameraEventsRequestSchemaV1  = "serviceradar.camera_events_request.v1"
	cameraEventsSchemaV1         = "serviceradar.camera_events.v1"

	cameraEventsActionPlan    = "plan"
	cameraEventsActionConnect = "connect"
	cameraEventsActionEvents  = "events"

	cameraEventsFailureAuthentication  = "authentication"
	cameraEventsFailureUnreachable     = "unreachable"
	cameraEventsFailureUnsupported     = "unsupported"
	cameraEventsFailureNotPermitted    = "not_permitted"
	cameraEventsFailureConnectionLimit = "connection_limit"
	cameraEventsFailureConnectionLost  = "connection_lost"
	cameraEventsFailurePlugin          = "plugin_failed"
	cameraEventsFailureEmit            = "emit_failed"

	// Keeps the answer to a plan run well below the size limit of a result.
	axisListenerPlanPage = 1000

	// Under the agent's own limit for a connect run.
	axisListenerConnectBudget = 15 * time.Second
)

type cameraEventsRequest struct {
	Schema  string                    `json:"schema"`
	Action  string                    `json:"action"`
	Offset  int                       `json:"offset"`
	Devices []cameraEventsDeviceInput `json:"devices"`
}

type cameraEventsDeviceInput struct {
	ID        string   `json:"id"`
	Locator   string   `json:"locator"`
	State     string   `json:"state"`
	Challenge string   `json:"challenge"`
	Messages  []string `json:"messages"`
}

type cameraEventsDocument struct {
	Schema       string                     `json:"schema"`
	FailureClass string                     `json:"failure_class,omitempty"`
	NextOffset   int                        `json:"next_offset,omitempty"`
	Devices      []cameraEventsDeviceAnswer `json:"devices,omitempty"`
}

type cameraEventsDeviceAnswer struct {
	ID                 string            `json:"id"`
	FailureClass       string            `json:"failure_class,omitempty"`
	URL                string            `json:"url,omitempty"`
	InsecureSkipVerify bool              `json:"insecure_skip_verify,omitempty"`
	Locator            string            `json:"locator,omitempty"`
	Headers            map[string]string `json:"headers,omitempty"`
	Messages           []string          `json:"messages,omitempty"`
	State              string            `json:"state,omitempty"`
}

//export listen_camera_events
func listen_camera_events() {
	defer limitAxisResponseBuffers()()
	document := cameraEventsDocument{FailureClass: cameraEventsFailurePlugin}
	if raw, err := loadRawConfigBytes(); err == nil {
		document = answerCameraEvents(raw)
	}
	document.Schema = cameraEventsSchemaV1

	payload, err := json.Marshal(document)
	if err == nil {
		err = sdk.SubmitResult(payload)
	}
	if err != nil {
		sdk.Log.Error("failed to submit camera events result")
	}
}

func answerCameraEvents(raw []byte) cameraEventsDocument {
	failed := cameraEventsDocument{FailureClass: cameraEventsFailurePlugin}
	var config map[string]json.RawMessage
	var request cameraEventsRequest
	if json.Unmarshal(raw, &config) != nil || json.Unmarshal(config[cameraEventsRequestConfigKey], &request) != nil ||
		request.Schema != cameraEventsRequestSchemaV1 {
		return failed
	}

	var document cameraEventsDocument
	switch request.Action {
	case cameraEventsActionPlan:
		planned, err := planAxisListeners(raw, request.Offset)
		if err != nil {
			sdk.Log.Warn("failed to list cameras for live events: " + err.Error())
			return failed
		}
		return planned
	case cameraEventsActionConnect:
		for _, device := range request.Devices {
			answer := connectAxisListener(context.Background(), raw, device)
			answer.ID = device.ID
			document.Devices = append(document.Devices, answer)
		}
	case cameraEventsActionEvents:
		for _, device := range request.Devices {
			document.Devices = append(document.Devices, readAxisListener(device))
		}
	default:
		return failed
	}
	return document
}

// listensForEvents is whether the agent should keep a connection to the camera.
func (cfg Config) listensForEvents() bool {
	return cfg.CollectEvents && effectiveEventMode(cfg) == axisEventModeListenWebSocket
}

// planAxisListeners lists the cameras to connect to among one page of targets.
func planAxisListeners(raw []byte, offset int) (cameraEventsDocument, error) {
	baseCfg, batch, err := decodeTargets(raw)
	if err != nil {
		return cameraEventsDocument{}, errors.New("the plugin configuration is not readable")
	}
	var document cameraEventsDocument
	index := 0
	err = eachAxisTarget(raw, baseCfg, batch, func(target axisTarget) {
		index++
		if index <= offset || index > offset+axisListenerPlanPage {
			return
		}
		cfg, err := resolveTargetConfig(baseCfg, target)
		if err != nil || !cfg.listensForEvents() {
			return
		}
		locator, err := json.Marshal(target)
		if err != nil {
			return
		}
		document.Devices = append(document.Devices, cameraEventsDeviceAnswer{
			ID:                 axisHTTPBaseHost(cfg),
			URL:                axisEventsURL(cfg),
			InsecureSkipVerify: cfg.InsecureSkipVerify,
			Locator:            string(locator),
		})
	})
	if index > offset+axisListenerPlanPage {
		document.NextOffset = offset + axisListenerPlanPage
	}
	return document, err
}

// eachAxisTarget visits every camera of the assignment, from the agent's target
// pages when it has them and else from the config itself.
func eachAxisTarget(raw []byte, baseCfg Config, batch axisTargetBatch, visit func(axisTarget)) error {
	layout := inspectPluginInputsLayout(raw)
	seen := 0
	if layout.isEnvelope {
		pageSize, _ := effectiveFleetBatchSettings(baseCfg)
		pager := newHostTargetPager(layout, pageSize, baseCfg)
		for {
			page, ok, err := pager.Next()
			if errors.Is(err, errHostABIUnsupported) {
				if layout.hasPaginated && !layout.paginatedEmpty {
					return errPaginatedTargetsMissing
				}
				break
			}
			if err != nil {
				return err
			}
			if !ok {
				break
			}
			for _, target := range page.Targets {
				seen++
				visit(target)
			}
		}
	}
	if seen == 0 && !layout.hasPaginated {
		for _, target := range batch.Targets {
			visit(target)
		}
	}
	return nil
}

// connectAxisListener answers the camera's login challenge, and on the first
// connection asks the camera which one it is.
func connectAxisListener(ctx context.Context, raw []byte, input cameraEventsDeviceInput) cameraEventsDeviceAnswer {
	failed := cameraEventsDeviceAnswer{FailureClass: cameraEventsFailurePlugin}
	baseCfg, _, err := decodeTargets(raw)
	if err != nil {
		return failed
	}
	var target axisTarget
	if json.Unmarshal([]byte(input.Locator), &target) != nil {
		return failed
	}
	cfg, err := resolveTargetConfig(baseCfg, target)
	if err != nil {
		return failed
	}
	client, err := newAxisHTTPClient(cfg, 10*time.Second)
	if err != nil {
		return failed
	}

	realm := ""
	if input.Challenge != "" {
		if !client.HasCredentials() {
			return cameraEventsDeviceAnswer{FailureClass: cameraEventsFailureAuthentication}
		}
		if challenge, ok := parseDigestChallenge(input.Challenge); ok {
			client.digest = challenge
			realm = challenge.realm
		} else {
			client.useBasic = true
		}
	}

	state := decodeAxisListenerState(input.State)
	// An AXIS camera's realm carries its serial number, so another realm is
	// another camera at this address.
	if !state.Identified || state.Realm != realm {
		ctx = axisDeadlineContext{Context: ctx, deadline: time.Now().Add(axisListenerConnectBudget)}
		lookup, err := newAxisHTTPClient(cfg, 10*time.Second)
		if err != nil {
			return failed
		}
		deviceInfo, endpoints := collectBasicDeviceInfo(ctx, lookup)
		if len(deviceInfo) == 0 && refusedAxisLogin(endpoints) {
			return cameraEventsDeviceAnswer{FailureClass: cameraEventsFailureAuthentication}
		}
		if len(deviceInfo) > 0 || state.CameraID == "" || state.Realm != realm {
			state.identify(deviceInfo, cfg, target, realm)
		}
	}

	header := client.cachedAuthHeader(http.MethodGet, client.base.URL(axisEventsWSPath(cfg.EventSources)))
	filters := axisWebSocketTopicFilters(cfg.EventTopicFilters, map[string]string{"ProdType": state.ProductType})
	return cameraEventsDeviceAnswer{
		Headers:  axisEventHeaders(header),
		Messages: []string{string(axisConfigureRequest(filters))},
		State:    state.encode(),
	}
}

func refusedAxisLogin(endpoints []EndpointResult) bool {
	for _, endpoint := range endpoints {
		if endpoint.Status == http.StatusUnauthorized {
			return true
		}
	}
	return false
}

// readAxisListener emits what is new in a camera's messages.
func readAxisListener(input cameraEventsDeviceInput) cameraEventsDeviceAnswer {
	state := decodeAxisListenerState(input.State)
	events := make([]sdk.OCSFEvent, 0, len(input.Messages))
	for _, message := range input.Messages {
		if rejected := axisConfigureError([]byte(message)); rejected != "" {
			sdk.Log.Warn("camera refused the event subscription: " + rejected)
			return cameraEventsDeviceAnswer{ID: input.ID, State: input.State, FailureClass: cameraEventsFailureUnsupported}
		}
		event := mapAxisWSEvent([]byte(message))
		if event != nil && state.isNews(axisEventNotification(*event)) {
			events = append(events, *event)
		}
	}
	if len(events) > 0 && emitAxisEvents(events, state.Host, state.CameraID) != nil {
		// With the state from before, the agent offers the same messages again.
		return cameraEventsDeviceAnswer{ID: input.ID, State: input.State, FailureClass: cameraEventsFailureEmit}
	}
	return cameraEventsDeviceAnswer{ID: input.ID, State: state.encode()}
}

// axisListenerState is what the agent keeps for the plugin between runs.
type axisListenerState struct {
	Host     string `json:"host"`
	CameraID string `json:"camera_id"`
	// Identified is false while CameraID is a guess, because the camera did not
	// say which one it is.
	Identified  bool   `json:"identified,omitempty"`
	ProductType string `json:"product_type,omitempty"`
	Realm       string `json:"realm,omitempty"`
	// Seen maps each state of the camera to its last value, both as digests.
	Seen map[string]string `json:"seen,omitempty"`
}

// axisListenerMaxSeen bounds the states remembered per camera. One beyond it is
// reported again after a reconnect, under the id it already has.
const axisListenerMaxSeen = 1500

func decodeAxisListenerState(raw string) axisListenerState {
	var state axisListenerState
	if raw != "" && json.Unmarshal([]byte(raw), &state) != nil {
		state = axisListenerState{}
	}
	if state.Seen == nil {
		state.Seen = map[string]string{}
	}
	return state
}

func (s *axisListenerState) encode() string {
	encoded, _ := json.Marshal(s)
	return string(encoded)
}

func (s *axisListenerState) identify(deviceInfo map[string]string, cfg Config, target axisTarget, realm string) {
	previous, previousRealm := s.CameraID, s.Realm
	s.Host, s.Realm = cfg.Host, realm
	endpoint := axisHTTPBaseHost(cfg)
	s.Identified = firstNonEmpty(deviceInfo, "S.Nbr", "SerialNumber", "Serial") != ""
	s.ProductType = firstNonEmpty(deviceInfo, "ProdType")
	if len(deviceInfo) == 0 {
		s.CameraID = firstNonBlank(target.Serial, axisIdentityMAC(target.MAC), axisEndpointID(endpoint))
	} else {
		s.CameraID = axisCameraID(deviceInfo, endpoint)
	}
	if previous != s.CameraID || (previousRealm != "" && realm != "" && previousRealm != realm) {
		s.Seen = map[string]string{}
	}
}

// isNews decides whether an event is worth storing, and remembers it.
//
// A new connection first repeats every state of the camera. Of those, only one
// that is active or has changed since is news. An event that does not say
// whether something is active counts as changed when its time or data differs.
func (s *axisListenerState) isNews(notification map[string]interface{}) bool {
	message, _ := notification["message"].(map[string]interface{})
	data, _ := message["data"].(map[string]interface{})
	active, known := axisEventState(data)
	timestamp := notification["timestamp"]
	if !known && timestamp == nil {
		return true
	}

	// The time of an inactive state is left out: a camera that restarted stamps
	// all of them anew.
	value := []interface{}{data}
	if active || !known {
		value = append(value, timestamp)
	}
	key := axisDigest([]interface{}{notification["topic"], message["source"], message["key"]}, 8)
	digest := axisDigest(value, 8)

	previous, seen := s.Seen[key]
	if previous == digest {
		return false
	}
	if !seen && len(s.Seen) >= axisListenerMaxSeen {
		return true
	}
	s.Seen[key] = digest
	return seen || active || !known
}
