package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strings"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"

	"github.com/carverauto/serviceradar/contrib/plugins/go/axis/internal/axisref"
)

const (
	axisBasicDeviceInfoPath = "/axis-cgi/basicdeviceinfo.cgi"
	axisAPIDiscoveryPath    = "/axis-cgi/apidiscovery.cgi"
	axisStreamProfilePath   = "/axis-cgi/streamprofile.cgi"
	axisParamDeviceInfoPath = "/axis-cgi/param.cgi?action=list&group=Brand,Properties.Firmware,Properties.System,Network.eth0"
	axisParamStreamPath     = "/axis-cgi/param.cgi?action=list&group=StreamProfile"
	axisDefaultProfileID    = "default"
)

var (
	basicDeviceInfoAllPropsBody          = []byte(`{"apiVersion":"1.0","method":"getAllProperties"}`)
	basicDeviceInfoUnrestrictedPropsBody = []byte(`{"apiVersion":"1.0","method":"getAllUnrestrictedProperties"}`)
	apiDiscoveryListBody                 = []byte(`{"apiVersion":"1.0","method":"getApiList"}`)
	streamProfileListBody                = []byte(`{"apiVersion":"1.0","method":"list","params":{"streamProfileName":[]}}`)
)

// cameraVAPIXClient is the HTTP transport surface used by VAPIX collectors and
// stream source resolution. When a client also implements PostJSONContext
// (all real axisHTTPClient instances do), modern AXIS OS JSON-RPC endpoints are
// preferred before falling back to legacy GET key=value endpoints.
type cameraVAPIXClient interface {
	cameraHTTPGetter
	PostJSONContext(context.Context, string, []byte) (*sdk.HTTPResponse, error)
}

func postJSONEndpoint(ctx context.Context, client cameraHTTPGetter, path string, body []byte) (EndpointResult, bool) {
	poster, ok := client.(cameraVAPIXClient)
	if !ok {
		return EndpointResult{}, false
	}
	resp, err := poster.PostJSONContext(ctx, path, body)
	if err != nil {
		return EndpointResult{Path: path, Error: err.Error()}, true
	}
	return EndpointResult{
		Path:       path,
		Status:     resp.Status,
		DurationMS: resp.Duration.Milliseconds(),
		BodyBytes:  len(resp.Body),
		Body:       string(resp.Body),
		Duration:   resp.Duration,
	}, true
}

// parseBasicDeviceInfoJSON parses AXIS OS VAPIX basicdeviceinfo.cgi JSON-RPC
// responses ({"apiVersion":"1.3","data":{"propertyList":{...}}}).
func parseBasicDeviceInfoJSON(body string) (map[string]string, bool) {
	trimmed := strings.TrimSpace(body)
	if !strings.HasPrefix(trimmed, "{") {
		return nil, false
	}

	var envelope struct {
		Error *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
		Data struct {
			PropertyList map[string]any `json:"propertyList"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(trimmed), &envelope); err != nil {
		return nil, false
	}
	if envelope.Error != nil || len(envelope.Data.PropertyList) == 0 {
		return nil, false
	}

	props := make(map[string]string, len(envelope.Data.PropertyList))
	for k, v := range envelope.Data.PropertyList {
		switch typed := v.(type) {
		case string:
			props[k] = strings.TrimSpace(typed)
		case nil:
		default:
			props[k] = strings.TrimSpace(fmt.Sprint(typed))
		}
	}
	if len(props) == 0 {
		return nil, false
	}
	return props, true
}

// normalizeParamDeviceInfo maps classic param.cgi Brand/Properties/Network
// keys onto the canonical basicdeviceinfo property names without losing the
// original keys.
func normalizeParamDeviceInfo(kv map[string]string) map[string]string {
	out := make(map[string]string, len(kv)+10)
	for k, v := range kv {
		out[k] = v
	}

	aliases := [][2]string{
		{"Brand", "root.Brand.Brand"},
		{"ProdFullName", "root.Brand.ProdFullName"},
		{"ProdNbr", "root.Brand.ProdNbr"},
		{"ProdShortName", "root.Brand.ProdShortName"},
		{"ProdType", "root.Brand.ProdType"},
		{"ProdVariant", "root.Brand.ProdVariant"},
		{"WebURL", "root.Brand.WebURL"},
		{"Version", "root.Properties.Firmware.Version"},
		{"BuildDate", "root.Properties.Firmware.BuildDate"},
		{"SerialNumber", "root.Properties.System.SerialNumber"},
		{"HardwareID", "root.Properties.System.HardwareID"},
		{"Architecture", "root.Properties.System.Architecture"},
		{"Soc", "root.Properties.System.Soc"},
		{"MACAddress", "root.Network.eth0.MACAddress"},
		{"IPAddress", "root.Network.eth0.IPAddress"},
	}

	for _, pair := range aliases {
		target, source := pair[0], pair[1]
		if strings.TrimSpace(out[target]) == "" {
			if value := strings.TrimSpace(kv[source]); value != "" {
				out[target] = value
			}
		}
	}
	return out
}

func mergeDeviceInfo(base, extra map[string]string) map[string]string {
	if len(base) == 0 && len(extra) == 0 {
		return nil
	}
	merged := make(map[string]string, len(base)+len(extra))
	for k, v := range base {
		merged[k] = v
	}
	for k, v := range extra {
		if strings.TrimSpace(merged[k]) == "" && strings.TrimSpace(v) != "" {
			merged[k] = v
		}
	}
	return merged
}

// normalizeAPIDiscoveryPayload compacts the verbose AXIS OS 11 apiList response
// into a bounded summary (apiVersion, api_count, apis map of id->version) while
// preserving legacy JSON payloads unchanged.
func normalizeAPIDiscoveryPayload(body []byte) (map[string]any, error) {
	var raw map[string]any
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil, err
	}

	data, ok := raw["data"].(map[string]any)
	if !ok {
		return raw, nil
	}
	apiList, ok := data["apiList"].([]any)
	if !ok {
		return raw, nil
	}

	apis := make(map[string]string, len(apiList))
	for _, entry := range apiList {
		item, ok := entry.(map[string]any)
		if !ok {
			continue
		}
		id, _ := item["id"].(string)
		version, _ := item["version"].(string)
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		apis[id] = strings.TrimSpace(version)
	}

	compact := map[string]any{
		"api_count": len(apis),
		"apis":      apis,
	}
	if apiVersion, ok := raw["apiVersion"].(string); ok && strings.TrimSpace(apiVersion) != "" {
		compact["apiVersion"] = strings.TrimSpace(apiVersion)
	}
	return compact, nil
}

// parseStreamProfileJSON parses AXIS OS streamprofile.cgi JSON-RPC responses
// ({"apiVersion":"1.0","method":"list","data":{"streamProfile":[...],"maxProfiles":26}}).
// It returns (profiles, true, nil) when the response is a valid JSON-RPC
// payload (even when streamProfile is empty on a factory-default camera).
func parseStreamProfileJSON(body string) ([]axisref.StreamProfile, bool, error) {
	trimmed := strings.TrimSpace(body)
	if !strings.HasPrefix(trimmed, "{") {
		return nil, false, nil
	}

	var envelope struct {
		Error *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
		Data *struct {
			StreamProfile []struct {
				Name        string `json:"name"`
				Description string `json:"description"`
				Parameters  string `json:"parameters"`
			} `json:"streamProfile"`
			MaxProfiles int `json:"maxProfiles"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(trimmed), &envelope); err != nil {
		return nil, false, err
	}
	if envelope.Error != nil {
		return nil, false, fmt.Errorf("vapix streamprofile error %d: %s", envelope.Error.Code, envelope.Error.Message)
	}
	if envelope.Data == nil {
		return nil, false, nil
	}

	profiles := make([]axisref.StreamProfile, 0, len(envelope.Data.StreamProfile))
	for i, item := range envelope.Data.StreamProfile {
		name := strings.TrimSpace(item.Name)
		id := name
		if id == "" {
			id = fmt.Sprintf("S%d", i)
		}
		profiles = append(profiles, axisref.StreamProfile{
			ID:          id,
			Name:        name,
			Description: strings.TrimSpace(item.Description),
			Parameters:  parseStreamQueryParams(item.Parameters),
		})
	}
	sort.SliceStable(profiles, func(i, j int) bool {
		return axisStreamProfileID(profiles[i]) < axisStreamProfileID(profiles[j])
	})
	return profiles, true, nil
}

func parseStreamQueryParams(raw string) map[string]string {
	params := map[string]string{}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return params
	}
	vals, err := url.ParseQuery(trimmed)
	if err != nil {
		return params
	}
	for key, values := range vals {
		if len(values) == 0 {
			continue
		}
		params[key] = values[0]
	}
	return params
}

func defaultAxisStreamProfile() axisref.StreamProfile {
	return axisref.StreamProfile{
		ID:          axisDefaultProfileID,
		Name:        axisDefaultProfileID,
		Description: "Default AXIS H.264 RTSP stream",
		Parameters: map[string]string{
			"videocodec": "h264",
		},
	}
}

// fetchAxisStreamProfiles queries streamprofile.cgi (modern JSON-RPC POST)
// with fallback to param.cgi?action=list&group=StreamProfile and legacy
// streamprofile.cgi?list. When the camera confirms stream profile support with
// zero custom profiles configured (factory default on AXIS OS), it synthesizes
// the default H.264 RTSP profile so discovery and live streaming work out of
// the box.
func fetchAxisStreamProfiles(ctx context.Context, client cameraHTTPGetter) ([]axisref.StreamProfile, bool, EndpointResult, error) {
	if postRes, supported := postJSONEndpoint(ctx, client, axisStreamProfilePath, streamProfileListBody); supported {
		if postRes.Error != "" {
			return nil, false, trimBody(postRes), fmt.Errorf("%s", postRes.Error)
		}
		if postRes.Status == http.StatusUnauthorized || postRes.Status == http.StatusForbidden {
			return nil, false, trimBody(postRes), nil
		}
		if postRes.Status == http.StatusOK {
			profiles, ok, err := parseStreamProfileJSON(postRes.Body)
			if err == nil && ok {
				postRes.KVCount = len(profiles)
				return profiles, true, trimBody(postRes), nil
			}
		}
		// Fall through to param.cgi / legacy GET on 404/405 or older VAPIX JSON error.
	}

	legacyRes := getEndpoint(ctx, client, axisStreamProfileListPath)
	if legacyRes.Error == "" && legacyRes.Status == http.StatusOK && strings.TrimSpace(legacyRes.Body) != "" {
		if kv, err := axisref.ParseKeyValueBody(legacyRes.Body); err == nil {
			legacyRes.KVCount = len(kv)
			legacyRes.KVSample = sampleKeys(kv, 8)
			return axisref.ParseStreamProfiles(kv), true, trimBody(legacyRes), nil
		} else {
			legacyRes.Error = "stream profile parse failed: " + err.Error()
			return nil, false, trimBody(legacyRes), err
		}
	}
	if legacyRes.Status == http.StatusUnauthorized || legacyRes.Status == http.StatusForbidden {
		return nil, false, trimBody(legacyRes), nil
	}

	paramRes := getEndpoint(ctx, client, axisParamStreamPath)
	if paramRes.Error == "" && paramRes.Status == http.StatusOK && strings.TrimSpace(paramRes.Body) != "" {
		if kv, err := axisref.ParseKeyValueBody(paramRes.Body); err == nil {
			paramRes.KVCount = len(kv)
			paramRes.KVSample = sampleKeys(kv, 8)
			return axisref.ParseStreamProfiles(kv), true, trimBody(paramRes), nil
		}
	}

	if legacyRes.Error != "" {
		return nil, false, trimBody(legacyRes), fmt.Errorf("%s", legacyRes.Error)
	}
	if paramRes.Status != 0 && paramRes.Status != http.StatusNotFound {
		return nil, false, trimBody(paramRes), nil
	}
	return nil, false, trimBody(legacyRes), nil
}
