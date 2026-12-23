package onvifreplayer

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/carverauto/serviceradar/demo/mqttemitter"
)

var errConfig = errors.New("configure onvif-replayer")

// ProfileSpec defines one virtual ONVIF media profile backed by an RTSP path.
type ProfileSpec struct {
	Token          string `json:"token"`
	Name           string `json:"name"`
	Path           string `json:"path"`
	ClipPath       string `json:"clip_path,omitempty"`
	ClipDurationMs int64  `json:"clip_duration_ms,omitempty"`
	Width          int    `json:"width"`
	Height         int    `json:"height"`
	Framerate      int    `json:"framerate"`
	Bitrate        int    `json:"bitrate"`
}

// Config is the runtime configuration for onvif-replayer.
type Config struct {
	HTTPAddr        string
	RTSPPort        int
	PublicHost      string
	PublicHTTPPort  int
	PublicRTSPPort  int
	Manufacturer    string
	Model           string
	FirmwareVersion string
	SerialNumber    string
	HardwareID      string
	MACAddress      string
	Username        string
	Password        string
	Profiles        []ProfileSpec

	ClipsDir    string
	MediamtxBin string
	FFmpegBin   string

	MQTT mqttemitter.Config
}

// DefaultProfiles returns a realistic dual-profile checkout camera layout.
func DefaultProfiles() []ProfileSpec {
	return []ProfileSpec{
		{
			Token:     "profile_main",
			Name:      "Checkout Main",
			Path:      "checkout-main",
			Width:     1280,
			Height:    720,
			Framerate: 30,
			Bitrate:   2048,
		},
		{
			Token:     "profile_sub",
			Name:      "Checkout Sub",
			Path:      "checkout-sub",
			Width:     640,
			Height:    360,
			Framerate: 15,
			Bitrate:   512,
		},
	}
}

// ConfigFromEnv reads runtime settings from environment variables.
func ConfigFromEnv() (Config, error) {
	rtspPort, err := envInt("ONVIF_RTSP_PORT", 8554)
	if err != nil {
		return Config{}, err
	}
	pubHTTPPort, err := envInt("ONVIF_PUBLIC_HTTP_PORT", 0)
	if err != nil {
		return Config{}, err
	}
	pubRTSPPort, err := envInt("ONVIF_PUBLIC_RTSP_PORT", rtspPort)
	if err != nil {
		return Config{}, err
	}
	username, err := secretValue("ONVIF_USERNAME")
	if err != nil {
		return Config{}, err
	}
	password, err := secretValue("ONVIF_PASSWORD")
	if err != nil {
		return Config{}, err
	}

	profiles := DefaultProfiles()
	if raw := strings.TrimSpace(os.Getenv("ONVIF_PROFILES_JSON")); raw != "" {
		var custom []ProfileSpec
		if err := json.Unmarshal([]byte(raw), &custom); err != nil {
			return Config{}, fmt.Errorf("%w: parse ONVIF_PROFILES_JSON: %w", errConfig, err)
		}
		if len(custom) == 0 {
			return Config{}, fmt.Errorf("%w: ONVIF_PROFILES_JSON must define at least one profile", errConfig)
		}
		profiles = custom
	}
	if defaultClip := strings.TrimSpace(os.Getenv("ONVIF_CLIP_PATH")); defaultClip != "" {
		for i := range profiles {
			if profiles[i].ClipPath == "" {
				profiles[i].ClipPath = defaultClip
			}
		}
	}

	for i := range profiles {
		p := &profiles[i]
		p.Token = strings.TrimSpace(p.Token)
		p.Name = strings.TrimSpace(p.Name)
		p.Path = strings.Trim(strings.TrimSpace(p.Path), "/")
		if p.Token == "" || p.Path == "" {
			return Config{}, fmt.Errorf("%w: profile %d requires non-empty token and path", errConfig, i)
		}
		if p.Name == "" {
			p.Name = p.Token
		}
		if p.Width <= 0 {
			p.Width = 1280
		}
		if p.Height <= 0 {
			p.Height = 720
		}
		if p.Framerate <= 0 {
			p.Framerate = 30
		}
		if p.Bitrate <= 0 {
			p.Bitrate = 2048
		}
	}

	serialNumber := envOr("ONVIF_SERIAL_NUMBER", "SR-ONVIF-CHECKOUT-01")
	mqttCfg, err := mqttemitter.ConfigFromEnv("onvif-replayer", []string{serialNumber})
	if err != nil {
		return Config{}, fmt.Errorf("%w: %w", errConfig, err)
	}

	return Config{
		HTTPAddr:        envOr("ONVIF_HTTP_ADDR", ":8080"),
		RTSPPort:        rtspPort,
		PublicHost:      strings.TrimSpace(os.Getenv("ONVIF_PUBLIC_HOST")),
		PublicHTTPPort:  pubHTTPPort,
		PublicRTSPPort:  pubRTSPPort,
		Manufacturer:    envOr("ONVIF_MANUFACTURER", "ServiceRadar"),
		Model:           envOr("ONVIF_MODEL", "Demo-ONVIF-POS-1080"),
		FirmwareVersion: envOr("ONVIF_FIRMWARE_VERSION", "1.0.0-demo"),
		SerialNumber:    serialNumber,
		HardwareID:      envOr("ONVIF_HARDWARE_ID", "sr-onvif-replayer-v1"),
		MACAddress:      envOr("ONVIF_MAC_ADDRESS", "02:53:52:00:01:01"),
		Username:        username,
		Password:        password,
		Profiles:        profiles,
		ClipsDir:        envOr("REPLAYER_CLIPS_DIR", "/var/lib/replayer/clips"),
		MediamtxBin:     envOr("REPLAYER_MEDIAMTX_BIN", "/usr/local/bin/mediamtx"),
		FFmpegBin:       envOr("REPLAYER_FFMPEG_BIN", "/usr/local/bin/ffmpeg"),
		MQTT:            mqttCfg,
	}, nil
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envInt(key string, fallback int) (int, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < 0 || v > 65535 {
		return 0, fmt.Errorf("%w: invalid %s=%q", errConfig, key, raw)
	}
	return v, nil
}

func secretValue(key string) (string, error) {
	if path := strings.TrimSpace(os.Getenv(key + "_FILE")); path != "" {
		raw, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("%w: read %s_FILE: %w", errConfig, key, err)
		}
		return strings.TrimSpace(string(raw)), nil
	}
	return strings.TrimSpace(os.Getenv(key)), nil
}
