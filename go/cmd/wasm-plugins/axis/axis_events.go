package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net"
	"strings"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// axisEventsURL is the address of the camera's event stream.
func axisEventsURL(cfg Config) string {
	scheme, _ := cfg.NormalizedScheme()
	wsScheme := "ws"
	if scheme == "https" {
		wsScheme = "wss"
	}
	return wsScheme + "://" + axisHTTPBaseHost(cfg) + axisEventsWSPath(cfg.EventSources)
}

// axisConfigureRequest subscribes a new connection. The camera answers with the
// current value of every state that matches, then with each change.
func axisConfigureRequest(topicFilters string) []byte {
	request, _ := json.Marshal(map[string]interface{}{
		"apiVersion": "1.0",
		"method":     "events:configure",
		"params": map[string]interface{}{
			"eventFilterList": buildAxisEventFilterList(topicFilters),
		},
	})
	return request
}

// axisActiveKeys name the value that says whether an event starts or ends
// something, in order of preference. Core reads the same keys to give an event
// its severity (ServiceRadar.EventWriter.AxisEventRule); both sides are tested
// against testdata/axis_event_states.json.
var axisActiveKeys = []string{
	"active", "tampering", "state", "logical_state", "triggered", "alarm", "detected", "disruption", "is_moving",
}

// axisEventState reads whether an event says that something is active. known is
// false when the event has no such value.
func axisEventState(data map[string]interface{}) (active, known bool) {
	for _, key := range axisActiveKeys {
		switch value := data[key].(type) {
		case nil:
			continue
		case bool:
			return value, true
		case float64:
			return value != 0, true
		case string:
			switch value {
			case "0", "false", "False", "FALSE", "inactive", "clear":
				return false, true
			}
			return true, true
		default:
			return true, true
		}
	}
	return false, false
}

func axisEventNotification(event sdk.OCSFEvent) map[string]interface{} {
	payload, _ := event.Unmapped["axis_ws_payload"].(map[string]interface{})
	params, _ := payload["params"].(map[string]interface{})
	notification, _ := params["notification"].(map[string]interface{})
	return notification
}

func axisDeviceMAC(deviceInfo map[string]string) string {
	for _, key := range []string{"MACAddress", "root.Network.eth0.MACAddress", "Network.HWaddress", "root.Network.HWaddress"} {
		if mac := axisIdentityMAC(deviceInfo[key]); mac != "" {
			return mac
		}
	}
	return ""
}

// axisIdentityMAC normalizes a MAC to 12 uppercase hex digits, returning "" for
// anything that is not a MAC or is the all-zeros or broadcast address.
func axisIdentityMAC(raw string) string {
	mac := normalizeHexIdentifier(raw)
	if len(mac) != 12 || mac == "000000000000" || mac == "FFFFFFFFFFFF" {
		return ""
	}
	if _, err := hex.DecodeString(mac); err != nil {
		return ""
	}
	return mac
}

func ipLiteralHost(host string) string {
	trimmed := strings.TrimSpace(host)
	if withoutPort, _, err := net.SplitHostPort(trimmed); err == nil {
		trimmed = withoutPort
	}
	trimmed = strings.TrimSuffix(strings.TrimPrefix(trimmed, "["), "]")
	if net.ParseIP(trimmed) != nil {
		return trimmed
	}
	return ""
}

// axisCameraID is the stable id inventory reports a camera under: serial, then
// normalized MAC, then an IP literal. Hostnames never derive a camera id.
func axisCameraID(deviceInfo map[string]string, host string) string {
	if id := firstNonEmpty(deviceInfo, "S.Nbr", "SerialNumber", "Serial"); id != "" {
		return id
	}
	if mac := axisDeviceMAC(deviceInfo); mac != "" {
		return mac
	}
	return ipLiteralHost(host)
}

// identifyAxisEvent names the camera the way inventory does, so that core finds
// the device, and gives the event an id of its own content. The camera stamps
// an event with the time its state last changed and repeats it to every new
// connection, so reading the same state again must not make another event.
func identifyAxisEvent(event *sdk.OCSFEvent, cameraID string) {
	if cameraID == "" {
		return
	}
	event.Device = map[string]interface{}{"uid": "axis:camera:" + cameraID, "type": "camera"}

	notification := axisEventNotification(*event)
	if _, stamped := parseAxisEventTimestamp(notification["timestamp"]); !stamped {
		return
	}
	event.ID = "axis-ws-" + axisDigest([]interface{}{cameraID, notification}, sha256.Size)
}

// axisDigest is a digest of value's JSON form, whose object keys are sorted.
func axisDigest(value interface{}, size int) string {
	encoded, _ := json.Marshal(value)
	sum := sha256.Sum256(encoded)
	return hex.EncodeToString(sum[:size])
}

// emitAxisEvents hands a camera's events to the agent. After an error it is
// safe to emit them again: they keep their ids.
func emitAxisEvents(events []sdk.OCSFEvent, cameraHost, cameraID string) error {
	for i := range events {
		identifyAxisEvent(&events[i], cameraID)
	}
	err := emitAxisTelemetry(events, cameraHost)
	if err != nil {
		sdk.Log.Warn("failed to emit axis telemetry: " + err.Error())
	}
	return err
}
