package main

import (
	"context"
	"encoding/json"
	"errors"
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

var errStreamTargetNotFound = errors.New("no camera in this consolidated assignment matches the relay source")

// decodeStreamConfig parses the streaming config (flat or plugin_inputs
// envelope). A consolidated envelope (template.rule_bindings) is resolved for
// the camera the relay source URL names, inline or through get_target_page,
// and fails when no target or binding matches. Otherwise the camera host comes
// from the envelope, or from the relay source URL when none was supplied.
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
	if baseCfg.RuleBindings != nil {
		target, lookupErr := findStreamTarget(raw, baseCfg, batch, relayHost)
		if lookupErr != nil {
			return StreamConfig{Relay: stream.Relay}, lookupErr
		}
		resolved, resolveErr := resolveTargetConfig(baseCfg, target)
		if resolveErr != nil {
			return StreamConfig{Relay: stream.Relay}, resolveErr
		}
		stream.Config = resolved
		return stream, nil
	}

	if strings.TrimSpace(stream.Host) == "" && relayHost != "" {
		stream.Host = relayHost
	}

	return stream, nil
}

func findStreamTarget(raw []byte, baseCfg Config, batch axisTargetBatch, relayHost string) (axisTarget, error) {
	if relayHost == "" {
		return axisTarget{}, errStreamTargetNotFound
	}
	if target, ok := batch.lookupHost(relayHost); ok {
		return target, nil
	}
	if len(batch.Targets) > 0 {
		return axisTarget{}, errStreamTargetNotFound
	}
	layout := inspectPluginInputsLayout(raw)
	if !layout.isEnvelope {
		return axisTarget{}, errStreamTargetNotFound
	}
	pageSize, _ := effectiveFleetBatchSettings(baseCfg)
	pager := newHostTargetPager(layout, pageSize, baseCfg)
	for {
		page, ok, err := pager.Next()
		if err != nil {
			return axisTarget{}, err
		}
		if !ok {
			return axisTarget{}, errStreamTargetNotFound
		}
		if target, found := (axisTargetBatch{Targets: page.Targets}).lookupHost(relayHost); found {
			return target, nil
		}
	}
}

func buildAxisStreamSourceURL(cfg StreamConfig) string {
	if cfg.Relay.SourceURL != "" {
		return cfg.Relay.SourceURL
	}

	return buildRTSPURL(axisRTSPHost(cfg.Config), nil)
}
