package main

import (
	"context"
	"net/http"
	"strings"
	"time"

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

// axisPTZTimeoutMS is the request timeout left for the optional PTZ request,
// which runs after everything else polled from a camera: the request timeout,
// cut to what is left before the deadline. ok is false when nothing is left
// and the request is not sent.
func axisPTZTimeoutMS(timeout time.Duration, deadline time.Time, hasDeadline bool) (int, bool) {
	if left := time.Until(deadline); hasDeadline && left < timeout {
		timeout = left
	}
	ms := int(timeout.Milliseconds())
	return ms, ms > 0
}

func collectAxisPTZ(ctx context.Context, client *axisHTTPClient) *CameraPTZ {
	deadline, hasDeadline := ctx.Deadline()
	timeoutMS, ok := axisPTZTimeoutMS(client.Timeout(), deadline, hasDeadline)
	if !ok || ctx.Err() != nil {
		return nil
	}
	resp, err := client.DoContext(ctx, sdk.HTTPRequest{
		Method:    http.MethodGet,
		URL:       client.base.URL(axisParamPTZPath),
		TimeoutMS: timeoutMS,
	})
	if err != nil {
		return nil
	}
	return axisPTZFromEndpoint(EndpointResult{Status: resp.Status, Body: string(resp.Body)})
}

// collectPTZBatch fills in the PTZ report of every identified camera, last in
// the page and within the fleet budget. A camera that does not answer, a batch
// that fails or a spent budget leaves no report and the cameras otherwise
// healthy.
func (b *batchHTTPExecutor) collectPTZBatch(cameras []*fleetCameraState) {
	timeoutMS, ok := axisPTZTimeoutMS(time.Duration(b.timeoutMS)*time.Millisecond, b.budget.deadline, true)
	if !ok {
		return
	}
	specs := make([]batchCallSpec, 0, len(cameras))
	for i, cam := range cameras {
		if cam.client == nil || len(cam.deviceInfo) == 0 {
			continue
		}
		specs = append(specs, batchCallSpec{
			camIdx: i,
			req: sdk.HTTPRequest{
				Method:    http.MethodGet,
				URL:       cam.client.base.URL(axisParamPTZPath),
				TimeoutMS: timeoutMS,
			},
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
