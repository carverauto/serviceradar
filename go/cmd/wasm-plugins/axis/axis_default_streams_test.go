package main

import (
	"context"
	"net/http"
	"net/url"
	"reflect"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

const axisNoStreamProfiles = `{"apiVersion":"1.0","method":"list","data":{"streamProfile":[],"maxProfiles":26}}`

func axisImageSizes(current, offered string) string {
	return "root.Image.I0.Appearance.Resolution=" + current + "\nroot.Properties.Image.Resolution=" + offered + "\n"
}

func axisProfileSizes(descriptor CameraDescriptor) map[string][2]any {
	sizes := map[string][2]any{}
	for _, profile := range descriptor.StreamProfiles {
		sizes[profile.ProfileName] = [2]any{profile.Metadata["width"], profile.Metadata["height"]}
	}
	return sizes
}

func TestAxisDefaultStreams(t *testing.T) {
	unsized := map[string][2]any{"default": {nil, nil}}
	cases := []struct {
		name  string
		route fakeAxisRoute
		want  map[string][2]any
	}{
		{
			name:  "largest size of the same shape up to 1280 wide",
			route: fakeAxisRoute{status: http.StatusOK, body: axisImageSizes("3840x2160", "3840x2160,1920x1080,1280x960,1280x720,640x480,640x360")},
			want:  map[string][2]any{"default": {3840.0, 2160.0}, "medium-1280x720": {1280.0, 720.0}},
		},
		{
			name:  "4:3 picture keeps its shape",
			route: fakeAxisRoute{status: http.StatusOK, body: axisImageSizes("2592x1944", "2592x1944,1280x960,1280x720")},
			want:  map[string][2]any{"default": {2592.0, 1944.0}, "medium-1280x960": {1280.0, 960.0}},
		},
		{
			name:  "no smaller size of the same shape",
			route: fakeAxisRoute{status: http.StatusOK, body: axisImageSizes("1280x720", "1920x1080,1280x720,640x480")},
			want:  map[string][2]any{"default": {1280.0, 720.0}},
		},
		{
			name:  "full size not reported",
			route: fakeAxisRoute{status: http.StatusOK, body: "root.Properties.Image.Resolution=1920x1080,1280x720\n"},
			want:  unsized,
		},
		{name: "request refused", route: fakeAxisRoute{status: http.StatusUnauthorized}, want: unsized},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			camera := newFakeAxisCamera(map[string]fakeAxisRoute{
				"POST " + axisStreamProfilePath: {status: http.StatusOK, body: axisNoStreamProfiles},
				"GET " + axisParamImageSizePath: tc.route,
			})
			details := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(true), camera))
			if !details.InventoryComplete {
				t.Fatal("inventory_complete = false, want true")
			}
			for _, ep := range details.Endpoints {
				if ep.Path == axisParamImageSizePath {
					t.Fatalf("optional size request %q was listed as an endpoint", axisParamImageSizePath)
				}
			}
			if len(details.CameraDescriptors) != 1 {
				t.Fatalf("descriptors = %d, want 1", len(details.CameraDescriptors))
			}
			if got := axisProfileSizes(details.CameraDescriptors[0]); !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("streams = %v, want %v", got, tc.want)
			}
		})
	}

	t.Run("camera with configured stream profiles skips image size request", func(t *testing.T) {
		camera := newFakeAxisCamera(nil)
		details := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(true), camera))
		if !details.InventoryComplete {
			t.Fatal("inventory_complete = false, want true")
		}
		for _, req := range camera.requests {
			if req == "GET "+axisParamImageSizePath {
				t.Fatalf("configured-profile camera issued unexpected size request: %v", camera.requests)
			}
		}
		want := map[string][2]any{"InventedMain": {1920.0, 1080.0}, "InventedSub": {640.0, 360.0}}
		if got := axisProfileSizes(details.CameraDescriptors[0]); !reflect.DeepEqual(got, want) {
			t.Fatalf("streams = %v, want %v", got, want)
		}
	})
}

func TestAxisDefaultStreamsInBatchedFleetPoll(t *testing.T) {
	fleet := &fleetMockHandler{cameras: map[string]fleetMockCamera{
		"192.0.2.51": {serial: "INVENTED0051", mac: "02:00:5E:10:00:51", model: "Q3999-TEST"},
		"192.0.2.52": {serial: "INVENTED0052", mac: "02:00:5E:10:00:52", model: "P3999-TEST"},
	}}
	installNativeHostABI(t, &nativeHostABIHooks{
		httpRequestBatch: batchHTTPHandlerFromSingle(func(ctx context.Context, req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
			parsed, err := url.Parse(req.URL)
			if err != nil {
				return nil, err
			}
			if parsed.Hostname() == "192.0.2.51" && parsed.RequestURI() == axisParamImageSizePath {
				return &sdk.HTTPResponse{Status: http.StatusOK, Body: []byte(axisImageSizes("1920x1080", "1920x1080,1280x720"))}, nil
			}
			return fleet.handle(ctx, req)
		}, nil),
	})

	_, status, summary, details := runFleetCheck(t, fleet, multiCameraEnvelope([]map[string]any{
		{"uid": "sr:cam-51", "ip": "192.0.2.51"},
		{"uid": "sr:cam-52", "ip": "192.0.2.52"},
	}, false))
	if status != string(sdk.StatusOK) {
		t.Fatalf("status = %q, want OK (summary=%q)", status, summary)
	}
	got := map[string]map[string][2]any{}
	for _, descriptor := range details.CameraDescriptors {
		got[descriptor.CameraID] = axisProfileSizes(descriptor)
	}
	want := map[string]map[string][2]any{
		"INVENTED0051": {"default": {1920.0, 1080.0}, "medium-1280x720": {1280.0, 720.0}},
		"INVENTED0052": {"default": {nil, nil}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("streams = %v, want %v", got, want)
	}
}
