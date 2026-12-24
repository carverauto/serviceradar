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
// preserving legacy JSON payloads that carry no data member unchanged.
func normalizeAPIDiscoveryPayload(body []byte) (map[string]any, error) {
	var raw map[string]any
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil, err
	}
	if _, hasError := raw["error"]; hasError {
		return nil, fmt.Errorf("camera returned a VAPIX error")
	}

	dataRaw, hasData := raw["data"]
	if !hasData {
		return raw, nil
	}
	data, ok := dataRaw.(map[string]any)
	if !ok {
		return nil, fmt.Errorf("data is not an object")
	}
	apiList, ok := data["apiList"].([]any)
	if !ok {
		return nil, fmt.Errorf("data.apiList is not a list")
	}

	apis := make(map[string]string, len(apiList))
	for i, entry := range apiList {
		item, ok := entry.(map[string]any)
		if !ok {
			return nil, fmt.Errorf("apiList[%d] is not an object", i)
		}
		id, _ := item["id"].(string)
		version, _ := item["version"].(string)
		id = strings.TrimSpace(id)
		version = strings.TrimSpace(version)
		if id == "" || version == "" {
			return nil, fmt.Errorf("apiList[%d] has no id or version", i)
		}
		apis[id] = version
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
// It returns (profiles, true, nil) only when data.streamProfile is present as
// a list (which is empty on a factory-default camera).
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
			StreamProfile *[]struct {
				Name        string `json:"name"`
				Description string `json:"description"`
				Parameters  string `json:"parameters"`
			} `json:"streamProfile"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(trimmed), &envelope); err != nil {
		return nil, false, err
	}
	if envelope.Error != nil {
		return nil, false, fmt.Errorf("vapix streamprofile error %d: %s", envelope.Error.Code, envelope.Error.Message)
	}
	if envelope.Data == nil || envelope.Data.StreamProfile == nil {
		return nil, false, nil
	}

	items := *envelope.Data.StreamProfile
	profiles := make([]axisref.StreamProfile, 0, len(items))
	for i, item := range items {
		name := strings.TrimSpace(item.Name)
		if name == "" {
			return nil, false, fmt.Errorf("stream profile %d has no name", i)
		}
		params, err := parseStreamQueryParams(item.Parameters)
		if err != nil {
			return nil, false, fmt.Errorf("stream profile %d parameters: %w", i, err)
		}
		profiles = append(profiles, axisref.StreamProfile{
			ID:          name,
			Name:        name,
			Description: strings.TrimSpace(item.Description),
			Parameters:  params,
		})
	}
	sort.SliceStable(profiles, func(i, j int) bool {
		return axisStreamProfileID(profiles[i]) < axisStreamProfileID(profiles[j])
	})
	return profiles, true, nil
}

func parseStreamQueryParams(raw string) (map[string]string, error) {
	params := map[string]string{}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return params, nil
	}
	vals, err := url.ParseQuery(trimmed)
	if err != nil {
		return nil, err
	}
	for key, values := range vals {
		if len(values) == 0 {
			continue
		}
		params[key] = values[0]
	}
	return params, nil
}

// parseStreamProfileKeyValue reads a legacy key=value stream profile list. It
// reports ok only when the body carries StreamProfile keys, ignores group-level
// scalars such as root.StreamProfile.MaxGroups, and rejects profiles without a
// name or with unreadable parameters.
func parseStreamProfileKeyValue(body string) ([]axisref.StreamProfile, bool) {
	kv, err := axisref.ParseKeyValueBody(body)
	if err != nil {
		return nil, false
	}
	evidence := false
	for key := range kv {
		for _, part := range strings.Split(key, ".") {
			if part == "StreamProfile" {
				evidence = true
			}
		}
	}
	if !evidence {
		return nil, false
	}

	parsed := axisref.ParseStreamProfiles(kv)
	profiles := make([]axisref.StreamProfile, 0, len(parsed))
	for _, profile := range parsed {
		if _, scalar := profile.RawFields[""]; scalar && len(profile.RawFields) == 1 {
			continue
		}
		if strings.TrimSpace(profile.Name) == "" {
			return nil, false
		}
		for field, value := range profile.RawFields {
			if strings.EqualFold(field, "parameters") {
				if _, err := parseStreamQueryParams(value); err != nil {
					return nil, false
				}
			}
		}
		profiles = append(profiles, profile)
	}
	return profiles, true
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

func profileEndpointResult(path string, resp *sdk.HTTPResponse, err error) EndpointResult {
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

func axisProfileAuthFailure(status int) *axisSourceFailure {
	if status != http.StatusUnauthorized && status != http.StatusForbidden {
		return nil
	}
	return &axisSourceFailure{
		sdk.CameraSourceFailureAuthentication,
		fmt.Sprintf("the camera rejected the plugin credentials (HTTP %d)", status),
	}
}

// fetchAxisStreamProfiles is the one stream profile lookup shared by inventory
// and source resolution. It queries streamprofile.cgi (modern JSON-RPC POST),
// then legacy streamprofile.cgi?list, then param.cgi?group=StreamProfile. A
// transport error or a 401/403 stops the lookup; any other unusable answer
// moves on to the next endpoint. A nil failure means the camera confirmed its
// profile list, which may be empty on a factory-default camera.
func fetchAxisStreamProfiles(ctx context.Context, client cameraHTTPGetter) ([]axisref.StreamProfile, EndpointResult, *axisSourceFailure) {
	if poster, ok := client.(cameraVAPIXClient); ok {
		resp, err := poster.PostJSONContext(ctx, axisStreamProfilePath, streamProfileListBody)
		res := profileEndpointResult(axisStreamProfilePath, resp, err)
		if err != nil {
			return nil, trimBody(res), classifyAxisTransportError(err)
		}
		if failure := axisProfileAuthFailure(resp.Status); failure != nil {
			return nil, trimBody(res), failure
		}
		if resp.Status == http.StatusOK {
			if profiles, ok, parseErr := parseStreamProfileJSON(res.Body); parseErr == nil && ok {
				res.KVCount = len(profiles)
				return profiles, trimBody(res), nil
			}
		}
	}

	var res EndpointResult
	var failure *axisSourceFailure
	for _, path := range []string{axisStreamProfileListPath, axisParamStreamPath} {
		resp, err := client.GetContext(ctx, path)
		res = profileEndpointResult(path, resp, err)
		if err != nil {
			return nil, trimBody(res), classifyAxisTransportError(err)
		}
		if authFailure := axisProfileAuthFailure(resp.Status); authFailure != nil {
			return nil, trimBody(res), authFailure
		}
		if resp.Status != http.StatusOK {
			failure = &axisSourceFailure{
				sdk.CameraSourceFailureConnectFailed,
				fmt.Sprintf("the camera answered the stream profile request with HTTP %d", resp.Status),
			}
			continue
		}
		profiles, ok := parseStreamProfileKeyValue(res.Body)
		if !ok {
			failure = &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the camera returned an unreadable stream profile list"}
			res.Error = failure.detail
			continue
		}
		res.KVCount = len(profiles)
		return profiles, trimBody(res), nil
	}
	return nil, trimBody(res), failure
}

// limitAxisResponseBuffers shrinks the buffer the SDK allocates for every HTTP
// response, 4 MiB by default, and returns a function that restores it. No VAPIX
// answer of a poll or a PTZ command comes near the limit, and collecting a
// default buffer before the next request takes the guest hundreds of
// milliseconds.
func limitAxisResponseBuffers() (restore func()) {
	previous := sdk.HTTP.MaxResponseBytes
	sdk.HTTP.MaxResponseBytes = 512 * 1024
	return func() { sdk.HTTP.MaxResponseBytes = previous }
}
