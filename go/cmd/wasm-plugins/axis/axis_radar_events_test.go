package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"reflect"
	"testing"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// filterRecordingSocket keeps the topic filters the plugin configures.
type filterRecordingSocket struct {
	stubAxisEventWebSocket
	filters *[]string
}

func (s *filterRecordingSocket) Send(raw []byte, _ time.Duration) error {
	var request struct {
		Params struct {
			EventFilterList []struct {
				TopicFilter string `json:"topicFilter"`
			} `json:"eventFilterList"`
		} `json:"params"`
	}
	if err := json.Unmarshal(raw, &request); err != nil {
		return err
	}
	for _, filter := range request.Params.EventFilterList {
		*s.filters = append(*s.filters, filter.TopicFilter)
	}
	return nil
}

func recordAxisEventFilters(t *testing.T) map[string]*[]string {
	t.Helper()
	original := axisEventWebSocketConnect
	t.Cleanup(func() { axisEventWebSocketConnect = original })

	byHost := map[string]*[]string{}
	axisEventWebSocketConnect = func(rawURL string, _ map[string]string, _ time.Duration, _ bool) (axisEventWebSocket, error) {
		parsed, err := url.Parse(rawURL)
		if err != nil {
			return nil, err
		}
		filters := &[]string{}
		byHost[parsed.Hostname()] = filters
		return &filterRecordingSocket{filters: filters}, nil
	}
	return byHost
}

var wantAxisRadarTopics = []string{
	"tnsaxis:RadarSource//.",
	"tns1:Device/tnsaxis:HardwareFailure/RadarFailure",
}

func TestAxisRadarEventTopicFilters(t *testing.T) {
	cases := []struct {
		name        string
		productType string
		configured  string
		want        []string
	}{
		{name: "radar default", productType: "Security Radar", want: wantAxisRadarTopics},
		{name: "blank configured list is no list", productType: "Security Radar", configured: " ,\n", want: wantAxisRadarTopics},
		{name: "operator filter wins", productType: "Security Radar", configured: "tns1:Device/Invented", want: []string{"tns1:Device/Invented"}},
		{name: "camera keeps every topic", productType: "Network Camera", want: []string{""}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			byHost := recordAxisEventFilters(t)
			device := newFakeAxisCamera(map[string]fakeAxisRoute{
				"GET " + axisBasicDeviceInfoPath: {
					status: http.StatusOK,
					body:   fakeAxisDeviceInfo + "ProdType=" + tc.productType + "\n",
				},
			})
			config := axisConfig(true)
			config["collect_events"] = true
			config["event_topic_filters"] = tc.configured
			runAxisCheck(t, config, device)

			got := byHost[fakeAxisHost]
			if got == nil || !reflect.DeepEqual(*got, tc.want) {
				t.Fatalf("topic filters = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestAxisRadarEventTopicFiltersInBatchedFleetPoll(t *testing.T) {
	byHost := recordAxisEventFilters(t)
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.71": {serial: "INVENTED0071", mac: "02:00:5E:10:00:71", model: "D9999-TEST"},
		"192.0.2.72": {serial: "INVENTED0072", mac: "02:00:5E:10:00:72", model: "P3999-TEST"},
	}}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			parsed, err := url.Parse(req.URL)
			if err != nil {
				return nil, err
			}
			if parsed.Hostname() == "192.0.2.71" && req.Method == http.MethodPost && parsed.Path == axisBasicDeviceInfoPath {
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(
					`{"data":{"propertyList":{"SerialNumber":"INVENTED0071","ProdType":"Security Radar"}}}`,
				)}, nil
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	env := multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-71", "ip": "192.0.2.71"},
		{"uid": "sr:cam-72", "ip": "192.0.2.72"},
	}, false)
	env["template"].(map[string]any)["collect_events"] = true
	if _, status, summary, _ := runFleetCheck(t, fleet, env); status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}

	got := map[string][]string{}
	for host, filters := range byHost {
		got[host] = *filters
	}
	want := map[string][]string{"192.0.2.71": wantAxisRadarTopics, "192.0.2.72": {""}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("topic filters by host = %v, want %v", got, want)
	}
}
