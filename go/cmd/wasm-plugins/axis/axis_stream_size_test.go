package main

import (
	"encoding/json"
	"net/http"
	"reflect"
	"testing"
)

func TestAxisStreamSizeAndBitrateInInventory(t *testing.T) {
	type size struct{ width, height, bitrate any }
	cases := []struct {
		name       string
		parameters string
		want       size
	}{
		{"maximum bitrate", "resolution=1920x1080&videobitratemode=mbr&videomaxbitrate=4000&videoabrtargetbitrate=9", size{1920.0, 1080.0, 4000000.0}},
		{"average bitrate", "resolution=640x360&videobitratemode=abr&videoabrtargetbitrate=500&videoabrmaxbitrate=1000", size{640.0, 360.0, 500000.0}},
		{"variable bitrate ignores a maximum", "resolution=640x360&videobitratemode=vbr&videomaxbitrate=4000", size{640.0, 360.0, nil}},
		{"limit left to the camera", "videobitratemode=mbr&videomaxbitrate=0", size{}},
		{"named resolution", "resolution=4CIF&videocodec=h264", size{}},
		{"malformed values", "resolution=1920x&videobitratemode=mbr&videomaxbitrate=high", size{}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			profiles, err := json.Marshal(map[string]any{
				"apiVersion": "1.0",
				"data":       map[string]any{"streamProfile": []map[string]string{{"name": "Invented", "parameters": tc.parameters}}},
			})
			if err != nil {
				t.Fatalf("encode profiles: %v", err)
			}
			camera := newFakeAxisCamera(map[string]fakeAxisRoute{
				"POST " + axisStreamProfilePath: {status: http.StatusOK, body: string(profiles)},
			})
			details := decodeAxisInventoryDetails(t, runAxisCheck(t, axisConfig(true), camera))
			if len(details.CameraDescriptors) != 1 || len(details.CameraDescriptors[0].StreamProfiles) != 1 {
				t.Fatalf("descriptors = %+v, want one with one profile", details.CameraDescriptors)
			}
			metadata := details.CameraDescriptors[0].StreamProfiles[0].Metadata
			got := size{metadata["width"], metadata["height"], metadata["bitrate"]}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("size = %+v, want %+v", got, tc.want)
			}
		})
	}
}
