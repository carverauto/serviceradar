package main

import (
	"context"
	"net/http"
	"strings"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

// axisParamPTZPath is asked separately from axisParamDeviceInfoPath: VAPIX does
// not document what a list answer looks like when one of its groups does not
// exist, and a fixed camera must not lose its identity over a missing PTZ group.
const axisParamPTZPath = "/axis-cgi/param.cgi?action=list&group=Properties.PTZ,PTZ.Support"

// CameraPTZ is what a camera can be told to do. A report with every field false
// says the camera is not PTZ; a descriptor without a report says nothing.
type CameraPTZ struct {
	PanTilt bool `json:"pan_tilt"`
	Zoom    bool `json:"zoom"`
	Presets bool `json:"presets"`
}

func collectAxisPTZ(ctx context.Context, client cameraHTTPGetter) *CameraPTZ {
	return axisPTZFromEndpoint(getEndpoint(ctx, client, axisParamPTZPath))
}

// collectPTZBatch fills in the PTZ report of every identified camera. A camera
// that does not answer, or a batch that fails, leaves no report and the cameras
// otherwise healthy.
func (b *batchHTTPExecutor) collectPTZBatch(cameras []*fleetCameraState) {
	specs := make([]batchCallSpec, 0, len(cameras))
	for i, cam := range cameras {
		if cam.client == nil || len(cam.deviceInfo) == 0 {
			continue
		}
		specs = append(specs, batchCallSpec{
			camIdx: i,
			req:    sdk.HTTPRequest{Method: http.MethodGet, URL: cam.client.base.URL(axisParamPTZPath)},
		})
	}
	if len(specs) == 0 {
		return
	}
	results, err := b.execute(cameras, specs)
	if err != nil {
		return
	}
	for i, spec := range specs {
		cam := cameras[spec.camIdx]
		cam.details.PTZ = axisPTZFromEndpoint(cam.toEndpointResult(axisParamPTZPath, results[i]))
	}
}

func axisPTZFromEndpoint(res EndpointResult) *CameraPTZ {
	if res.Error != "" || res.Status != http.StatusOK {
		return nil
	}
	return parseAxisPTZ(res.Body)
}

// parseAxisPTZ reads Properties.PTZ and PTZ.Support.S1, the flags of video
// channel 1, which is the channel the reported streams show. It returns nil when
// the answer does not say whether the camera is PTZ or a flag it needs cannot
// be read.
func parseAxisPTZ(body string) *CameraPTZ {
	params := map[string]string{}
	for _, line := range strings.Split(body, "\n") {
		// A line without "=" is a VAPIX error comment for one group.
		if key, value, ok := strings.Cut(line, "="); ok {
			key = strings.TrimPrefix(strings.TrimSpace(key), "root.")
			params[key] = strings.ToLower(strings.TrimSpace(value))
		}
	}

	isPTZ, ok := axisYesNo(params, "Properties.PTZ.PTZ")
	if !ok {
		return nil
	}
	if !isPTZ {
		return &CameraPTZ{}
	}
	// Digital PTZ moves a crop of the picture, not the camera.
	if _, present := params["Properties.PTZ.DigitalPTZ"]; present {
		digital, ok := axisYesNo(params, "Properties.PTZ.DigitalPTZ")
		if !ok {
			return nil
		}
		if digital {
			return &CameraPTZ{}
		}
	}

	const support = "PTZ.Support.S1."
	var flags [4]bool
	for i, name := range []string{"ContinuousPan", "ContinuousTilt", "ContinuousZoom", "ServerPreset"} {
		switch params[support+name] {
		case "true":
			flags[i] = true
		case "false":
		default:
			return nil
		}
	}
	return &CameraPTZ{PanTilt: flags[0] && flags[1], Zoom: flags[2], Presets: flags[3]}
}

func axisYesNo(params map[string]string, key string) (value, ok bool) {
	switch params[key] {
	case "yes":
		return true, true
	case "no":
		return false, true
	default:
		return false, false
	}
}
