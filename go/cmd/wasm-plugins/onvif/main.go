package main

import (
	"encoding/json"
	"fmt"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func main() {}

func submitResult(res *sdk.Result) {
	_ = sdk.Execute(func() (*sdk.Result, error) {
		return res, nil
	})
}

//export run_check
func run_check() {
	// Ensure TinyGo retains JSON reflection metadata for Config when _start is skipped.
	var initCfg Config
	_ = json.Unmarshal([]byte(`{"host":"x"}`), &initCfg)

	var raw json.RawMessage
	if err := sdk.LoadConfig(&raw); err != nil {
		submitResult(sdk.Critical("failed to load plugin config: " + err.Error()))
		return
	}

	req, requested, err := sdk.ParseCameraSourceResolutionRequest(raw)
	if err != nil {
		_ = sdk.SubmitCameraSourceFailure(sdk.CameraSourceFailureNotFound, err.Error())
		return
	}

	cfg, err := decodeConfig(raw)
	if err != nil {
		if requested {
			_ = sdk.SubmitCameraSourceFailure(sdk.CameraSourceFailureNotFound, err.Error())
			return
		}
		submitResult(sdk.Critical("invalid onvif-camera configuration: " + err.Error()))
		return
	}

	if requested {
		resolvedURL, failClass, resErr := resolveONVIFCameraSource(cfg, req, sdk.HTTP.Do)
		if resErr != nil {
			_ = sdk.SubmitCameraSourceFailure(failClass, resErr.Error())
			return
		}
		_ = sdk.SubmitCameraSourceURL(resolvedURL)
		return
	}

	omitAddresses, err := sdk.ParseOmitCameraStreamAddresses(raw)
	if err != nil {
		submitResult(sdk.Critical("invalid camera stream address option: " + err.Error()))
		return
	}

	details, total, available, err := collectInventory(cfg, omitAddresses, sdk.HTTP.Do)
	if err != nil {
		submitResult(sdk.Critical(err.Error()))
		return
	}

	status := sdk.StatusOK
	summary := fmt.Sprintf("onvif-camera: %d/%d cameras available", available, total)
	if available == 0 {
		status = sdk.StatusCritical
	} else if available < total {
		status = sdk.StatusWarning
	}

	res := sdk.NewResult().
		WithStatus(status).
		WithSummary(summary).
		WithPerfdata(fmt.Sprintf("onvif_cameras_total=%d;;;; onvif_cameras_available=%d;;;;", total, available))

	if encoded, err := json.Marshal(details); err == nil {
		res = res.WithDetails(string(encoded))
	}

	submitResult(res)
}

//export stream_camera
func stream_camera() {
	var initCfg StreamConfig
	_ = json.Unmarshal([]byte(`{"host":"x"}`), &initCfg)

	var raw json.RawMessage
	if err := sdk.LoadConfig(&raw); err != nil {
		sdk.Log.Error("onvif-camera-stream: load config failed: " + err.Error())
		return
	}

	cfg, err := decodeStreamConfig(raw)
	if err != nil {
		sdk.Log.Error("onvif-camera-stream: decode config failed: " + err.Error())
		return
	}

	if err := streamONVIFCamera(cfg, cfg.parseTimeout()); err != nil {
		sdk.Log.Error("onvif-camera-stream: " + err.Error())
	}
}
