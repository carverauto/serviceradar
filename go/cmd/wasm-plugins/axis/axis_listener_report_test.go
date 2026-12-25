package main

import (
	"strings"
	"testing"
)

func listenerStatus(fields map[string]any) map[string]any {
	status := map[string]any{"schema": "serviceradar.camera_events_status.v1", "planned": true}
	for key, value := range fields {
		status[key] = value
	}
	return status
}

func TestAxisListenerConditionIsReported(t *testing.T) {
	host := func(class string) []any {
		return []any{map[string]any{"id": "192.0.2.21", "failure_class": class}}
	}
	cases := map[string]struct {
		status  any
		state   string
		warning string
	}{
		"connected":            {listenerStatus(nil), "connected", ""},
		"first attempt":        {listenerStatus(map[string]any{"devices": host("")}), "connecting", ""},
		"refused login":        {listenerStatus(map[string]any{"devices": host("authentication")}), "disconnected", "refused the login"},
		"connection limit":     {listenerStatus(map[string]any{"devices": host("connection_limit")}), "disconnected", "limit"},
		"not planned yet":      {listenerStatus(map[string]any{"planned": false}), "connecting", ""},
		"planning failed":      {listenerStatus(map[string]any{"planned": false, "failure_class": "plugin_failed"}), "disconnected", "could not prepare"},
		"more than was listed": {listenerStatus(map[string]any{"omitted": 3}), "unknown", ""},
		"older agent":          {nil, "disconnected", "agent is too old"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
				"192.0.2.21": {serial: "02005E100021", mac: "02:00:5E:10:00:21", model: "P3999-TEST"},
			}}
			config := map[string]any{
				"host": "192.0.2.21", "username": "invented-user", "password": "invented-pass",
				"collect_events": true, "event_mode": "listen_websocket",
			}
			if tc.status != nil {
				config["_serviceradar_camera_events_status"] = tc.status
			}
			_, status, summary, details := runFleetCheck(t, fleet, config)
			if len(details.CameraDescriptors) != 1 {
				t.Fatalf("descriptors = %+v", details.CameraDescriptors)
			}
			metadata := details.CameraDescriptors[0].Metadata
			if metadata["event_mode"] != "listen_websocket" || metadata["event_listener"] != tc.state {
				t.Fatalf("metadata = %v", metadata)
			}
			warning, _ := metadata["event_listener_warning"].(string)
			if tc.warning == "" {
				if warning != "" || status != "OK" {
					t.Fatalf("status %s with warning %q", status, warning)
				}
				return
			}
			if status != "WARNING" || !strings.Contains(warning, tc.warning) || !strings.Contains(summary, tc.warning) {
				t.Fatalf("status %s, warning %q, summary %q", status, warning, summary)
			}
		})
	}
}

func TestAxisListenerWarnsOnlyForTheDisconnectedFleetCamera(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.21": {serial: "02005E100021", mac: "02:00:5E:10:00:21", model: "P3999-TEST"},
		"192.0.2.22": {serial: "02005E100022", mac: "02:00:5E:10:00:22", model: "P3999-TEST"},
	}}
	config := listenerFleet()
	config["inputs"].([]map[string]any)[0]["items"] = config["inputs"].([]map[string]any)[0]["items"].([]map[string]any)[:2]
	config["_serviceradar_camera_events_status"] = listenerStatus(map[string]any{
		"devices": []any{map[string]any{"id": "192.0.2.22", "failure_class": "unreachable"}},
	})

	_, status, _, details := runFleetCheck(t, fleet, config)
	if status != "WARNING" {
		t.Fatalf("status = %s", status)
	}
	states := map[string]any{}
	for _, descriptor := range details.CameraDescriptors {
		states[descriptor.CameraID] = descriptor.Metadata["event_listener"]
	}
	if len(states) != 2 || states["02005E100021"] != "connected" || states["02005E100022"] != "disconnected" {
		t.Fatalf("listeners = %v", states)
	}
}
