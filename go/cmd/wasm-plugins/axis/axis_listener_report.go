package main

import (
	"encoding/json"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// The agent tells a scheduled run which cameras it has no event connection to.
const (
	cameraEventsStatusConfigKey = "_serviceradar_camera_events_status"
	cameraEventsStatusSchemaV1  = "serviceradar.camera_events_status.v1"

	axisListenerConnected    = "connected"
	axisListenerConnecting   = "connecting"
	axisListenerDisconnected = "disconnected"
	axisListenerUnknown      = "unknown"

	axisListenerWarningPrefix = "live events are not connected: "
	axisListenerNeedsAgent    = "the agent is too old to keep event connections open"
)

type cameraEventsStatus struct {
	Schema       string `json:"schema"`
	FailureClass string `json:"failure_class"`
	Planned      bool   `json:"planned"`
	Devices      []struct {
		ID           string `json:"id"`
		FailureClass string `json:"failure_class"`
	} `json:"devices"`
	Omitted int `json:"omitted"`
}

// axisListenerReport is nil when the agent sent no status, because it predates
// event connections.
type axisListenerReport struct {
	failure      string
	planned      bool
	incomplete   bool
	disconnected map[string]string // host to failure class
}

func parseAxisListenerReport(raw []byte) *axisListenerReport {
	var config struct {
		Status cameraEventsStatus `json:"_serviceradar_camera_events_status"`
	}
	if json.Unmarshal(raw, &config) != nil || config.Status.Schema != cameraEventsStatusSchemaV1 {
		return nil
	}
	report := &axisListenerReport{
		failure:      config.Status.FailureClass,
		planned:      config.Status.Planned,
		incomplete:   config.Status.Omitted > 0,
		disconnected: make(map[string]string, len(config.Status.Devices)),
	}
	for _, device := range config.Status.Devices {
		report.disconnected[device.ID] = device.FailureClass
	}
	return report
}

// condition is how the connection to host is doing, with a warning when an
// operator should know.
func (r *axisListenerReport) condition(host string) (state, warning string) {
	if r == nil {
		return axisListenerDisconnected, axisListenerWarningPrefix + axisListenerNeedsAgent
	}
	if !r.planned {
		if r.failure == "" {
			return axisListenerConnecting, ""
		}
		return axisListenerDisconnected, axisListenerWarningPrefix + axisListenerFailureText(r.failure)
	}
	failure, disconnected := r.disconnected[host]
	switch {
	case disconnected && failure == "":
		return axisListenerConnecting, ""
	case disconnected:
		return axisListenerDisconnected, axisListenerWarningPrefix + axisListenerFailureText(failure)
	case r.incomplete:
		return axisListenerUnknown, ""
	default:
		return axisListenerConnected, ""
	}
}

func axisListenerFailureText(class string) string {
	switch class {
	case cameraEventsFailureAuthentication:
		return "the camera refused the login"
	case cameraEventsFailureUnreachable:
		return "the camera does not answer"
	case cameraEventsFailureUnsupported:
		return "the camera refused the event subscription"
	case cameraEventsFailureNotPermitted:
		return "the plugin is not allowed to connect to this address or port"
	case cameraEventsFailureConnectionLimit:
		return "the agent has reached its limit of open plugin connections"
	case cameraEventsFailureConnectionLost:
		return "the connection was lost"
	default:
		return "the plugin could not prepare the connection"
	}
}

// attachAxisListener reports the event connection of a camera that has one.
func attachAxisListener(details *ResultDetails, cfg Config) {
	if !cfg.listensForEvents() {
		return
	}
	state, warning := cfg.listeners.condition(axisHTTPBaseHost(cfg))
	details.ListenerWarning = warning
	for i := range details.CameraDescriptors {
		metadata := details.CameraDescriptors[i].Metadata
		metadata["event_listener"] = state
		metadata["event_listener_warning"] = warning
	}
}

// statusWithListener turns a healthy camera into a warning while its events do
// not arrive. The camera itself stays available.
func (d ResultDetails) statusWithListener(status sdk.Status) sdk.Status {
	if status == sdk.StatusOK && d.ListenerWarning != "" {
		return sdk.StatusWarning
	}
	return status
}
