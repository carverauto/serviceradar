package main

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type RelayConfig = sdk.CameraRelayConfig

type StreamConfig struct {
	Config
	Relay RelayConfig `json:"relay"`
}

type axisMediaOpenRequest = sdk.CameraMediaOpenRequest
type axisMediaChunkMetadata = sdk.CameraMediaChunkMetadata
type axisMediaHeartbeat = sdk.CameraMediaHeartbeat

func webSocketConnect(rawURL string, headers map[string]string, timeout time.Duration, insecureSkipVerify bool) (*sdk.WebSocketConn, error) {
	return sdk.WebSocketDialRequestContext(
		context.Background(),
		sdk.WebSocketDialRequest{
			URL:                rawURL,
			Headers:            headers,
			InsecureSkipVerify: insecureSkipVerify,
		},
		timeout,
	)
}

func openAxisMediaSession(req axisMediaOpenRequest) (*sdk.CameraMediaStream, error) {
	return sdk.OpenCameraMediaStream(req)
}

func writeAxisMedia(stream *sdk.CameraMediaStream, meta axisMediaChunkMetadata, payload []byte) error {
	return stream.Write(meta, payload)
}

func heartbeatAxisMedia(stream *sdk.CameraMediaStream, heartbeat axisMediaHeartbeat) error {
	return stream.Heartbeat(heartbeat)
}

func closeAxisMedia(stream *sdk.CameraMediaStream, reason string) error {
	return stream.Close(reason)
}

func loadStreamConfig() (StreamConfig, error) {
	raw, err := loadRawConfigBytes()
	if err != nil {
		return StreamConfig{Config: defaultConfig()}, err
	}
	return decodeStreamConfig(raw)
}

// decodeStreamConfig parses the streaming config (flat or plugin_inputs
// envelope), applying per-target rule_bindings when present, then injects the
// camera host from the relay source URL when no host was supplied inline or
// via the per-target envelope.
func decodeStreamConfig(raw []byte) (StreamConfig, error) {
	baseCfg, batch, err := decodeTargets(raw)
	stream := StreamConfig{Config: baseCfg}
	if err != nil {
		return stream, err
	}

	if len(strings.TrimSpace(string(raw))) > 0 {
		var relayHolder struct {
			Relay RelayConfig `json:"relay"`
		}
		if unmarshalErr := json.Unmarshal(raw, &relayHolder); unmarshalErr == nil {
			stream.Relay = relayHolder.Relay
		}
	}

	relayHost := hostFromRelaySourceURL(stream.Relay.SourceURL)
	if relayHost != "" {
		if target, ok := batch.lookup(relayHost); ok {
			resolved, resolveErr := resolveTargetConfig(baseCfg, target)
			if resolveErr != nil {
				return stream, resolveErr
			}
			stream.Config = resolved
			return stream, nil
		}
	}

	if len(batch.Targets) > 0 {
		resolved, resolveErr := resolveTargetConfig(baseCfg, batch.Targets[0])
		if resolveErr != nil {
			return stream, resolveErr
		}
		stream.Config = resolved
	}

	if strings.TrimSpace(stream.Host) == "" && relayHost != "" {
		stream.Host = relayHost
	}

	return stream, nil
}

func buildAxisStreamSourceURL(cfg StreamConfig) string {
	if cfg.Relay.SourceURL != "" {
		return cfg.Relay.SourceURL
	}

	return buildRTSPURL(axisRTSPHost(cfg.Config), nil)
}
