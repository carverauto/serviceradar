package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"strconv"
	"strings"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const maxRetrieveDevices = 32

type RetrieveDevice struct {
	DeviceID   string `json:"device_id"`
	DeviceUID  string `json:"device_uid"`
	DriverName string `json:"driver_name,omitempty"`
	Vendor     string `json:"vendor,omitempty"`
	Model      string `json:"model,omitempty"`
	OS         string `json:"os,omitempty"`
}

func (d RetrieveDevice) VendorSyntax() string {
	return mapVendorSyntax(naDeviceMeta{
		Driver: d.DriverName,
		Vendor: d.Vendor,
		Model:  d.Model,
		OS:     d.OS,
	})
}

func runtimeRetrieveDevices(raw map[string]json.RawMessage) ([]RetrieveDevice, error) {
	encoded, hasDevices := raw["devices"]
	if invocationJSON, ok := raw["action_invocation"]; ok {
		var invocation struct {
			InputValues map[string]json.RawMessage `json:"input_values"`
		}
		if err := json.Unmarshal(invocationJSON, &invocation); err != nil {
			return nil, runError("opentext_nom_config_invocation_invalid")
		}
		if input, present := invocation.InputValues["devices"]; present {
			encoded, hasDevices = input, true
		} else if _, hasID := invocation.InputValues["device_id"]; hasID {
			// A requested single-device action overrides a configured batch.
			hasDevices = false
		} else if _, hasUID := invocation.InputValues["device_uid"]; hasUID {
			hasDevices = false
		}
	}
	var devices []RetrieveDevice
	if hasDevices {
		if err := json.Unmarshal(encoded, &devices); err != nil {
			return nil, runError("opentext_nom_devices_invalid")
		}
	} else {
		devices = []RetrieveDevice{singleRetrieveDeviceFromRaw(raw)}
	}
	if len(devices) == 0 || len(devices) > maxRetrieveDevices {
		return nil, runError("opentext_nom_devices_invalid")
	}
	ids, uids := make(map[string]bool), make(map[string]bool)
	for i := range devices {
		id, valid := parseDeviceID(devices[i].DeviceID)
		uid := strings.TrimSpace(devices[i].DeviceUID)
		if !valid || uid == "" {
			return nil, runError("opentext_nom_devices_invalid")
		}
		devices[i].DeviceID, devices[i].DeviceUID = strconv.FormatInt(id, 10), uid
		if ids[devices[i].DeviceID] || uids[uid] {
			return nil, runError("opentext_nom_devices_duplicate")
		}
		ids[devices[i].DeviceID], uids[uid] = true, true
	}
	return devices, nil
}

func loadRuntimeConfig() (Config, error) {
	var raw map[string]json.RawMessage
	if err := sdk.LoadConfig(&raw); err != nil {
		return Config{}, runError("opentext_nom_config_read_failed")
	}
	payload, err := runtimeConfigPayload(raw)
	if err != nil {
		return Config{}, runError("opentext_nom_config_invocation_invalid")
	}
	cfg, err := ParseConfig(payload)
	if err != nil {
		return Config{}, runError(configErrorCode(err))
	}
	return cfg, nil
}

func configErrorCode(err error) string {
	message := err.Error()
	classifications := []struct {
		fragment string
		code     string
	}{
		{"instance_id", "opentext_nom_config_instance_invalid"},
		{"nnm_url", "opentext_nom_config_nnm_url_invalid"},
		{"token_url", "opentext_nom_config_token_url_invalid"},
		{"api_url", "opentext_nom_config_api_url_invalid"},
		{"must match nnm_url", "opentext_nom_config_token_url_mismatch"},
		{"queries must contain", "opentext_nom_config_query_count_invalid"},
		{"name is invalid", "opentext_nom_config_query_name_invalid"},
		{"name is duplicated", "opentext_nom_config_query_name_duplicate"},
		{"parameters must not be empty", "opentext_nom_config_query_parameters_empty"},
		{"must be a string", "opentext_nom_config_query_string_invalid"},
		{"must be boolean", "opentext_nom_config_query_boolean_invalid"},
		{"integer array", "opentext_nom_config_query_ids_invalid"},
		{"is not allowed", "opentext_nom_config_query_filter_not_allowed"},
		{"invalid string", "opentext_nom_config_query_string_value_invalid"},
		{"parameter", "opentext_nom_config_query_parameter_invalid"},
		{"queries", "opentext_nom_config_queries_invalid"},
		{"max_rows", "opentext_nom_config_max_rows_invalid"},
		{"page_size", "opentext_nom_config_page_size_invalid"},
		{"max_result_bytes", "opentext_nom_config_result_limit_invalid"},
		{"request_timeout_seconds", "opentext_nom_config_timeout_invalid"},
		{"max_retries", "opentext_nom_config_retries_invalid"},
		{"trailing data", "opentext_nom_config_trailing_data"},
	}
	for _, classification := range classifications {
		if strings.Contains(message, classification.fragment) {
			return classification.code
		}
	}
	return "opentext_nom_config_decode_failed"
}

func runtimeConfigPayload(raw map[string]json.RawMessage) ([]byte, error) {
	if raw == nil {
		return nil, errors.New("runtime configuration is missing")
	}
	if invocationJSON, ok := raw["action_invocation"]; ok && len(bytes.TrimSpace(invocationJSON)) > 0 {
		var invocation struct {
			InputValues map[string]json.RawMessage `json:"input_values"`
		}
		if err := json.Unmarshal(invocationJSON, &invocation); err != nil {
			return nil, errors.New("action invocation is invalid")
		}
		for key, value := range invocation.InputValues {
			raw[key] = value
		}
	}
	delete(raw, "action_invocation")
	delete(raw, "plugin_config")
	delete(raw, "plugin_config_base64")
	for _, key := range checkOnlyConfigKeys {
		delete(raw, key)
	}
	for _, key := range ncmOnlyConfigKeys {
		delete(raw, key)
	}

	return json.Marshal(raw)
}

func loadRuntimeActionID() string {
	raw := loadRawConfigMap()
	if raw == nil {
		return ""
	}
	invocationJSON, ok := raw["action_invocation"]
	if !ok || len(bytes.TrimSpace(invocationJSON)) == 0 {
		return ""
	}
	var invocation struct {
		ActionID string `json:"action_id"`
	}
	if err := json.Unmarshal(invocationJSON, &invocation); err != nil {
		return ""
	}
	return strings.TrimSpace(invocation.ActionID)
}

func deviceIdentityFromRaw(raw map[string]json.RawMessage) (deviceID, deviceUID string) {
	device := singleRetrieveDeviceFromRaw(raw)
	return device.DeviceID, device.DeviceUID
}

func singleRetrieveDeviceFromRaw(raw map[string]json.RawMessage) RetrieveDevice {
	if raw == nil {
		return RetrieveDevice{}
	}
	var (
		device    RetrieveDevice
		targetUID string
		target    map[string]any
	)
	if invocationJSON, ok := raw["action_invocation"]; ok && len(bytes.TrimSpace(invocationJSON)) > 0 {
		var invocation struct {
			ActionID    string           `json:"action_id"`
			InputValues map[string]any   `json:"input_values"`
			Targets     []map[string]any `json:"targets"`
		}
		if err := json.Unmarshal(invocationJSON, &invocation); err == nil {
			device.DeviceID = stringFromAny(invocation.InputValues["device_id"])
			device.DeviceUID = stringFromAny(invocation.InputValues["device_uid"])
			device.DriverName = stringFromAny(invocation.InputValues["driver_name"])
			device.Vendor = stringFromAny(invocation.InputValues["vendor"])
			device.Model = stringFromAny(invocation.InputValues["model"])
			device.OS = stringFromAny(invocation.InputValues["os"])
			if len(invocation.Targets) > 0 {
				target = invocation.Targets[0]
				targetUID = stringFromAny(target["device_uid"])
			}
		}
	}
	if device.DeviceID == "" {
		device.DeviceID = stringFromRaw(raw, "device_id")
	}
	if device.DeviceUID == "" {
		device.DeviceUID = stringFromRaw(raw, "device_uid")
	}
	if device.DeviceUID == "" {
		device.DeviceUID = targetUID
	}
	if device.DriverName == "" {
		device.DriverName = stringFromRaw(raw, "driver_name")
	}
	if device.Vendor == "" {
		device.Vendor = stringFromRaw(raw, "vendor")
	}
	if device.Model == "" {
		device.Model = stringFromRaw(raw, "model")
	}
	if device.OS == "" {
		device.OS = stringFromRaw(raw, "os")
	}
	if target != nil {
		meta := deviceMetaFromItem(target)
		if device.DriverName == "" {
			device.DriverName = meta.Driver
		}
		if device.Vendor == "" {
			device.Vendor = meta.Vendor
		}
		if device.Model == "" {
			device.Model = meta.Model
		}
		if device.OS == "" {
			device.OS = meta.OS
		}
	}
	return device
}

func loadRawConfigMap() map[string]json.RawMessage {
	var raw map[string]json.RawMessage
	if err := sdk.LoadConfig(&raw); err != nil {
		return nil
	}
	return raw
}

func stringFromRaw(raw map[string]json.RawMessage, key string) string {
	value, ok := raw[key]
	if !ok {
		return ""
	}
	var text string
	if err := json.Unmarshal(value, &text); err != nil {
		return ""
	}
	return strings.TrimSpace(text)
}

func stringFromAny(value any) string {
	text, _ := value.(string)
	return strings.TrimSpace(text)
}
