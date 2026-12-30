package main

import (
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"github.com/carverauto/serviceradar/contrib/plugins/go/internal/camerartsp"
)

func buildStreamSourceURL(cfg StreamConfig) string {
	if strings.TrimSpace(cfg.Relay.SourceURL) != "" {
		return strings.TrimSpace(cfg.Relay.SourceURL)
	}
	return buildRTSPSourceURL(cfg.RTSPScheme, cfg.Host, cfg.RTSPPort, cfg.StreamPath, cfg.Username, cfg.Password)
}

func streamRTSPCamera(cfg StreamConfig, timeout time.Duration) error {
	sourceURL := buildStreamSourceURL(cfg)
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
