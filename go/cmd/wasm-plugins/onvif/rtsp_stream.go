package main

import (
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"github.com/carverauto/serviceradar/contrib/plugins/go/internal/camerartsp"
)

func resolveStreamSourceURL(cfg StreamConfig, timeout time.Duration, do httpDoFunc) (string, error) {
	if strings.TrimSpace(cfg.Relay.SourceURL) != "" {
		return injectURLCredentials(cfg.Relay.SourceURL, cfg.Username, cfg.Password), nil
	}

	targets, err := cfg.resolveTargets()
	if err != nil {
		return "", err
	}
	target := targets[0]
	_, mediaURL, _, profiles, err := queryTargetONVIF(do, target, timeout)
	if err != nil {
		return "", err
	}
	if len(profiles) == 0 {
		return "", errSourceNotFound
	}
	uri, err := getStreamURIForProfile(do, target, mediaURL, profiles[0].Token, timeout)
	if err != nil {
		return "", err
	}
	return injectURLCredentials(uri, target.Username, target.Password), nil
}

func streamONVIFCamera(cfg StreamConfig, timeout time.Duration) error {
	sourceURL, err := resolveStreamSourceURL(cfg, timeout, sdk.HTTP.Do)
	if err != nil {
		return err
	}

	endpoint, err := sdk.ParseRTSPEndpoint(sourceURL, cfg.Username, cfg.Password)
	if err != nil {
		return err
	}

	conn, err := sdk.DialRTSPTransport(endpoint, timeout, cfg.InsecureSkipVerify)
	if err != nil {
		return err
	}
	defer func() { _ = conn.Close() }()

	initial, teardown, err := camerartsp.Play(conn, timeout, endpoint, endpoint.BaseURL+endpoint.RequestURI)
	if err != nil {
		return err
	}
	defer func() { _ = teardown() }()

	stream, err := sdk.OpenCameraMediaStream(sdk.CameraMediaOpenRequest{
		TrackID:       "video",
		Codec:         "h264",
		PayloadFormat: "annexb",
	})
	if err != nil {
		return err
	}

	bridge := camerartsp.Bridge{
		Now: time.Now, IdleError: errRTSPStreamIdle,
		Write: stream.Write, Heartbeat: stream.Heartbeat,
	}
	closeReason, err := bridge.Relay(conn, initial)
	_ = stream.Close(closeReason)
	return err
}
