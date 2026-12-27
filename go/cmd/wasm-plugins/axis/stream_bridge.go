package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"strconv"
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
		target, lookupErr := findStreamTarget(raw, baseCfg, batch, stream.Relay.SourceURL)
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

// findStreamTarget returns the one target whose resolved RTSP endpoint (host
// and rtsp_port) the relay source URL names, inline or across every target
// page. A relay endpoint several targets share selects none of them.
func findStreamTarget(raw []byte, baseCfg Config, batch axisTargetBatch, relaySourceURL string) (axisTarget, error) {
	endpoint := relayRTSPEndpoint(relaySourceURL)
	if endpoint == "" {
		return axisTarget{}, errStreamTargetNotFound
	}
	var found axisTarget
	matches := 0
	collect := func(targets []axisTarget) {
		for _, t := range targets {
			if targetRTSPEndpoint(baseCfg, t) == endpoint {
				found = t
				matches++
			}
		}
	}
	if len(batch.Targets) > 0 {
		collect(batch.Targets)
	} else {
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
				break
			}
			collect(page.Targets)
		}
	}
	if matches != 1 {
		return axisTarget{}, errStreamTargetNotFound
	}
	return found, nil
}

func relayRTSPEndpoint(sourceURL string) string {
	parsed, err := url.Parse(strings.TrimSpace(sourceURL))
	if err != nil {
		return ""
	}
	return rtspEndpointKey(parsed.Hostname(), parsed.Port())
}

func targetRTSPEndpoint(baseCfg Config, t axisTarget) string {
	cfg, err := resolveTargetConfig(baseCfg, t)
	if err != nil {
		cfg = baseCfg
		cfg.Host = t.Host
	}
	port := ""
	if cfg.RTSPPort > 0 {
		port = strconv.Itoa(cfg.RTSPPort)
	}
	return rtspEndpointKey(stripHostPort(cfg.Host), port)
}

func rtspEndpointKey(host, port string) string {
	host = strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	if host == "" {
		return ""
	}
	if port == "" {
		port = strconv.Itoa(defaultAxisRTSPPort)
	}
	return net.JoinHostPort(host, port)
}

func buildAxisStreamSourceURL(cfg StreamConfig) string {
	if cfg.Relay.SourceURL != "" {
		return cfg.Relay.SourceURL
	}

	return buildRTSPURL(axisRTSPHost(cfg.Config), nil)
}
