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

// collectAxisPTZ asks a single camera for its PTZ report, after everything
// else polled from it and before cutoff, which the caller has already moved up
// to ctx's deadline. Nothing left before cutoff means no request and no report.
func collectAxisPTZ(ctx context.Context, client *axisHTTPClient, cutoff axisFleetBudget) *CameraPTZ {
	timeout, ok := cutoff.requestTimeout(client.Timeout(), 1)
	if !ok || ctx.Err() != nil {
		return nil
	}
	resp, err := client.doContextBefore(axisDeadlineContext{Context: ctx, deadline: cutoff.deadline}, sdk.HTTPRequest{
		Method:    http.MethodGet,
		URL:       client.base.URL(axisParamPTZPath),
		TimeoutMS: int(timeout.Milliseconds()),
	}, &cutoff)
	if err != nil {
		return nil
	}
	return axisPTZFromEndpoint(EndpointResult{Status: resp.Status, Body: string(resp.Body)})
}

// axisPTZMinRequest sizes a batch. Even with less time left, one round can
// still run if the cutoff allows a whole millisecond.
const axisPTZMinRequest = 50 * time.Millisecond

// axisPTZFirstCamera varies the starting point so partial sweeps do not
// always favor the first cameras on a page.
var axisPTZFirstCamera = func(n int) int { return int(time.Now().UnixNano() % int64(n)) }

// collectPTZBatch fills in the PTZ report of identified cameras of a page,
// after their streams and events and before cutoff. Each request may use only
// its share of the time left across the rounds of requests still queued. When
// that share would fall below axisPTZMinRequest, only the cameras that fit are
// asked, in page order from axisPTZFirstCamera. A camera that does not answer
// or is not asked, a batch that fails or a spent cutoff leaves no report and
// the cameras otherwise healthy.
func (b *batchHTTPExecutor) collectPTZBatch(cameras []*fleetCameraState, cutoff axisFleetBudget) {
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
	if fit := b.ptzCamerasThatFit(len(specs), time.Until(cutoff.deadline)); fit < len(specs) {
		first := axisPTZFirstCamera(len(specs))
		picked := make([]batchCallSpec, fit)
		for k := range picked {
			picked[k] = specs[(first+k)%len(specs)]
		}
		specs = picked
	}
	rounds := b.requestRounds(len(specs))
	for i := range specs {
		timeout, ok := cutoff.requestTimeout(cameras[specs[i].camIdx].client.Timeout(), rounds)
		if !ok {
			return
		}
		specs[i].req.TimeoutMS = int(timeout.Milliseconds())
	}
	results, err := b.executeBefore(cameras, specs, &cutoff)
	if err != nil {
		return
	}
	for i, spec := range specs {
		cam := cameras[spec.camIdx]
		cam.details.PTZ = axisPTZFromEndpoint(cam.toEndpointResult(axisParamPTZPath, results[i]))
	}
}

func (b *batchHTTPExecutor) ptzCamerasThatFit(n int, left time.Duration) int {
	rounds := max(int(left/axisPTZMinRequest), 1)
	for n > 1 && b.requestRounds(n) > rounds {
		n--
	}
	return n
}

// unspentPTZReserve is the part of the PTZ reserve that the PTZ passes of
// earlier pages have not used, which event collection still leaves alone.
func (b *batchHTTPExecutor) unspentPTZReserve() time.Duration {
	return max(axisFleetRunBudget/axisPTZReserveShare-b.ptzSpent, 0)
}

// collectPagePTZ runs a page's PTZ pass. The last page may use all the time
// left. A page followed by another may use a quarter of the time left, or,
// while events are read over the pull WebSocket, an equal share of the unspent
// reserve across the pages still to come, this one included, and at least
// axisPTZMinRequest while the reserve lasts. The time it takes then moves the
// later pages' event deadline by as much.
func (b *batchHTTPExecutor) collectPagePTZ(cameras []*fleetCameraState, hasMore bool, fleetCamerasLeft int) {
	if !hasMore {
		b.collectPTZBatch(cameras, b.budget)
		return
	}
	if !collectsWebSocketEvents(cameras) {
		b.collectPTZBatch(cameras, axisFleetBudget{deadline: time.Now().Add(time.Until(b.budget.deadline) / 4)})
		return
	}
	pagesLeft := max((fleetCamerasLeft+b.pageSize-1)/b.pageSize, 2)
	unspent := b.unspentPTZReserve()
	started := time.Now()
	cutoff := axisFleetBudget{deadline: started.Add(max(unspent/time.Duration(pagesLeft), min(axisPTZMinRequest, unspent)))}
	if b.budget.deadline.Before(cutoff.deadline) {
		cutoff = b.budget
	}
	b.collectPTZBatch(cameras, cutoff)
	b.ptzSpent += time.Since(started)
}

func collectsWebSocketEvents(cameras []*fleetCameraState) bool {
	for _, cam := range cameras {
		if cam.client != nil && cam.eventMode == axisEventModePullWebSocket && cam.cfg.CollectEvents {
			return true
		}
	}
	return false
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
	params := parseAxisParams(body)

	isPTZ, ok := axisYesNo(params, "Properties.PTZ.PTZ")
	if !ok {
		return nil
	}
	// Digital PTZ moves a crop of the picture, not the camera.
	var digital bool
	if _, present := params["Properties.PTZ.DigitalPTZ"]; present {
		if digital, ok = axisYesNo(params, "Properties.PTZ.DigitalPTZ"); !ok {
			return nil
		}
	}
	if !isPTZ || digital {
		return &CameraPTZ{}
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

// parseAxisParams reads a param.cgi list answer into lower case values by
// parameter name without the leading "root.".
func parseAxisParams(body string) map[string]string {
	params := map[string]string{}
	for _, line := range strings.Split(body, "\n") {
		// A line without "=" is a VAPIX error comment for one group.
		if key, value, ok := strings.Cut(line, "="); ok {
			key = strings.TrimPrefix(strings.TrimSpace(key), "root.")
			params[key] = strings.ToLower(strings.TrimSpace(value))
		}
	}
	return params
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
