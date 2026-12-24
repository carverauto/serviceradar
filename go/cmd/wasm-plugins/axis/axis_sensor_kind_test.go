package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"reflect"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func TestAxisSensorKindInInventory(t *testing.T) {
	cases := []struct {
		name        string
		productLine string
		want        string
	}{
		{name: "radar", productLine: "ProdType=Security Radar\n", want: "radar"},
		{name: "radar in another case", productLine: "ProdType=SECURITY radar\n", want: "radar"},
		{name: "camera", productLine: "ProdType=Network Camera\n", want: "camera"},
		{name: "empty product type", productLine: "ProdType=\n"},
		{name: "no product type"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			device := newFakeAxisCamera(map[string]fakeAxisRoute{
				"GET " + axisBasicDeviceInfoPath: {status: http.StatusOK, body: fakeAxisDeviceInfo + tc.productLine},
			})
			details := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(true), device))
			if len(details.CameraDescriptors) != 1 || !details.InventoryComplete {
				t.Fatalf("descriptors = %d, inventory_complete = %v", len(details.CameraDescriptors), details.InventoryComplete)
			}
			descriptor := details.CameraDescriptors[0]
			if descriptor.SensorKind != tc.want {
				t.Fatalf("sensor_kind = %q, want %q", descriptor.SensorKind, tc.want)
			}
			if descriptor.CameraID != "INVENTED0001" || len(descriptor.StreamProfiles) == 0 {
				t.Fatalf("descriptor lost its identity or streams: %+v", descriptor)
			}
		})
	}
}

func TestAxisSensorKindInBatchedFleetPoll(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.61": {serial: "INVENTED0061", mac: "02:00:5E:10:00:61", model: "D9999-TEST"},
		"192.0.2.62": {serial: "INVENTED0062", mac: "02:00:5E:10:00:62", model: "P3999-TEST"},
		"192.0.2.63": {serial: "INVENTED0063", mac: "02:00:5E:10:00:63", model: "P3998-TEST"},
	}}
	productTypes := map[string]string{"192.0.2.61": "Security Radar", "192.0.2.62": "Network Camera"}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			parsed, err := url.Parse(req.URL)
			if err != nil {
				return nil, err
			}
			productType, ok := productTypes[parsed.Hostname()]
			if !ok || req.Method != http.MethodPost || parsed.Path != axisBasicDeviceInfoPath {
				return fleet.handle(ctx, req)
			}
			body, err := json.Marshal(map[string]any{"data": map[string]any{"propertyList": map[string]string{
				"SerialNumber": fleet.cameras[parsed.Hostname()].serial,
				"ProdType":     productType,
			}}})
			return &sdk.HTTPResponse{Status: http.StatusOK, Body: body}, err
		}, nil),
	})

	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-61", "ip": "192.0.2.61"},
		{"uid": "sr:cam-62", "ip": "192.0.2.62"},
		{"uid": "sr:cam-63", "ip": "192.0.2.63"},
	}, false))
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}

	got := map[string]string{}
	for _, descriptor := range details.CameraDescriptors {
		got[descriptor.CameraID] = descriptor.SensorKind
	}
	want := map[string]string{"INVENTED0061": "radar", "INVENTED0062": "camera", "INVENTED0063": ""}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("sensor kinds = %v, want %v", got, want)
	}
}
