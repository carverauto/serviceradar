package main

import (
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type onvifError string

func (e onvifError) Error() string { return string(e) }

const (
	errDeviceInfoUnread onvifError = "camera identity not read"
	errMissingHost      onvifError = "onvif-camera: missing target host"
	errRTSPStreamIdle   onvifError = "rtsp stream idle"
	errSourceNotFound   onvifError = "onvif camera or profile not found"
	errUnauthorized     onvifError = "onvif authentication failed"
)

type Config struct {
	Host               string `json:"host"`
	Scheme             string `json:"scheme"`
	HTTPPort           int    `json:"http_port"`
	DeviceServicePath  string `json:"device_service_path"`
	DisplayName        string `json:"display_name"`
	Username           string `json:"username"`
	Password           string `json:"password"`
	InsecureSkipVerify bool   `json:"insecure_skip_verify"`
	Timeout            string `json:"timeout"`
	TimeoutMS          int    `json:"timeout_ms"`

	targetItems []pluginInputItem
}

type StreamConfig struct {
	Config
	Relay sdk.CameraRelayConfig `json:"relay"`
}

type pluginInputsEnvelope struct {
	Schema   string            `json:"schema"`
	Template json.RawMessage   `json:"template"`
	Inputs   []pluginInputSpec `json:"inputs"`
}

type pluginInputSpec struct {
	Entity string            `json:"entity"`
	Items  []pluginInputItem `json:"items"`
}

type pluginInputItem struct {
	UID       string `json:"uid"`
	DeviceUID string `json:"device_uid"`
	DeviceID  string `json:"device_id"`
	IP        string `json:"ip"`
	DeviceIP  string `json:"device_ip"`
	Host      string `json:"host"`
	Hostname  string `json:"hostname"`
	Name      string `json:"name"`
	MAC       string `json:"mac"`
	Serial    string `json:"serial"`
}

type onvifTarget struct {
	Host               string
	IP                 string
	Scheme             string
	HTTPPort           int
	DeviceServicePath  string
	DisplayName        string
	DeviceUID          string
	MAC                string
	Serial             string
	Username           string
	Password           string
	InsecureSkipVerify bool
}

func defaultConfig() Config {
	return Config{
		Scheme:            "http",
		DeviceServicePath: "/onvif/device_service",
		Timeout:           "15s",
	}
}

func decodeConfig(raw []byte) (Config, error) {
	cfg := defaultConfig()
	if strings.TrimSpace(string(raw)) == "" {
		return cfg, nil
	}

	var env pluginInputsEnvelope
	if err := json.Unmarshal(raw, &env); err == nil && env.Schema == "serviceradar.plugin_inputs.v1" {
		if len(strings.TrimSpace(string(env.Template))) > 0 {
			if err := json.Unmarshal(env.Template, &cfg); err != nil {
				return cfg, fmt.Errorf("decode template config: %w", err)
			}
		}
		for _, in := range env.Inputs {
			cfg.targetItems = append(cfg.targetItems, in.Items...)
		}
	} else {
		if err := json.Unmarshal(raw, &cfg); err != nil {
			return cfg, fmt.Errorf("decode config: %w", err)
		}
	}

	normalizeConfig(&cfg)
	return cfg, nil
}

func decodeStreamConfig(raw []byte) (StreamConfig, error) {
	cfg, err := decodeConfig(raw)
	sc := StreamConfig{Config: cfg}
	if err != nil {
		return sc, err
	}
	if len(strings.TrimSpace(string(raw))) > 0 {
		var holder struct {
			Relay sdk.CameraRelayConfig `json:"relay"`
		}
		if err := json.Unmarshal(raw, &holder); err == nil {
			sc.Relay = holder.Relay
		}
	}
	if strings.TrimSpace(sc.Host) == "" && strings.TrimSpace(sc.Relay.SourceURL) != "" {
		if parsed, err := url.Parse(sc.Relay.SourceURL); err == nil {
			if host := parsed.Hostname(); host != "" {
				sc.Host = host
			}
		}
	}
	return sc, nil
}

func normalizeConfig(cfg *Config) {
	cfg.Host = strings.TrimSpace(cfg.Host)
	switch strings.ToLower(strings.TrimSpace(cfg.Scheme)) {
	case "https":
		cfg.Scheme = "https"
	default:
		cfg.Scheme = "http"
	}
	if cfg.HTTPPort < 0 || cfg.HTTPPort > 65535 {
		cfg.HTTPPort = 0
	}
	cfg.DeviceServicePath = strings.TrimSpace(cfg.DeviceServicePath)
	if cfg.DeviceServicePath == "" {
		cfg.DeviceServicePath = "/onvif/device_service"
	} else if !strings.HasPrefix(cfg.DeviceServicePath, "/") {
		cfg.DeviceServicePath = "/" + cfg.DeviceServicePath
	}
	cfg.DisplayName = strings.TrimSpace(cfg.DisplayName)
	cfg.Username = strings.TrimSpace(cfg.Username)
}

func (c Config) parseTimeout() time.Duration {
	if c.TimeoutMS > 0 {
		return time.Duration(c.TimeoutMS) * time.Millisecond
	}
	if strings.TrimSpace(c.Timeout) != "" {
		if d, err := time.ParseDuration(strings.TrimSpace(c.Timeout)); err == nil && d > 0 {
			return d
		}
	}
	return 15 * time.Second
}

func (c Config) resolveTargets() ([]onvifTarget, error) {
	if len(c.targetItems) > 0 {
		out := make([]onvifTarget, 0, len(c.targetItems))
		for _, item := range c.targetItems {
			host := firstNonEmpty(item.IP, item.DeviceIP, item.Host, item.Hostname, item.Name)
			if host == "" {
				continue
			}
			out = append(out, onvifTarget{
				Host:               host,
				IP:                 firstNonEmpty(literalIPOrEmpty(item.IP), literalIPOrEmpty(item.DeviceIP), literalIPOrEmpty(host)),
				Scheme:             c.Scheme,
				HTTPPort:           c.HTTPPort,
				DeviceServicePath:  c.DeviceServicePath,
				DisplayName:        firstNonEmpty(item.Name, item.Hostname, host),
				DeviceUID:          firstNonEmpty(item.DeviceUID, item.UID, item.DeviceID),
				MAC:                strings.TrimSpace(item.MAC),
				Serial:             strings.TrimSpace(item.Serial),
				Username:           c.Username,
				Password:           c.Password,
				InsecureSkipVerify: c.InsecureSkipVerify,
			})
		}
		if len(out) > 0 {
			return out, nil
		}
	}

	if c.Host == "" {
		return nil, errMissingHost
	}

	return []onvifTarget{{
		Host:               c.Host,
		IP:                 literalIPOrEmpty(c.Host),
		Scheme:             c.Scheme,
		HTTPPort:           c.HTTPPort,
		DeviceServicePath:  c.DeviceServicePath,
		DisplayName:        firstNonEmpty(c.DisplayName, c.Host),
		Username:           c.Username,
		Password:           c.Password,
		InsecureSkipVerify: c.InsecureSkipVerify,
	}}, nil
}

func (t onvifTarget) deviceServiceURL() string {
	return buildHTTPURL(t.Scheme, t.Host, t.HTTPPort, t.DeviceServicePath)
}

func buildHTTPURL(scheme, host string, port int, path string) string {
	hostPort := host
	if port > 0 && !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
		hostPort = net.JoinHostPort(host, strconv.Itoa(port))
	} else if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
		hostPort = "[" + host + "]"
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return scheme + "://" + hostPort + path
}

func normalizeMediaXAddr(target onvifTarget, rawXAddr string) string {
	parsed, err := url.Parse(strings.TrimSpace(rawXAddr))
	if err != nil || parsed.Path == "" {
		return buildHTTPURL(target.Scheme, target.Host, target.HTTPPort, "/onvif/media_service")
	}
	// Preserve the configured target host/scheme/port when the camera advertises
	// a loopback or different internal address behind NAT/Services.
	return buildHTTPURL(target.Scheme, target.Host, target.HTTPPort, parsed.Path)
}

func originFromURL(raw string) string {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return ""
	}
	return strings.ToLower(parsed.Scheme) + "://" + parsed.Host
}

func stripURLCredentials(raw string) string {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return strings.TrimSpace(raw)
	}
	parsed.User = nil
	return parsed.String()
}

func injectURLCredentials(raw, username, password string) string {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return strings.TrimSpace(raw)
	}
	if parsed.User == nil && username != "" {
		if password != "" {
			parsed.User = url.UserPassword(username, password)
		} else {
			parsed.User = url.User(username)
		}
	}
	return parsed.String()
}

func literalIPOrEmpty(host string) string {
	trimmed := strings.Trim(strings.TrimSpace(host), "[]")
	if ip := net.ParseIP(trimmed); ip != nil {
		return ip.String()
	}
	return ""
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if trimmed := strings.TrimSpace(v); trimmed != "" {
			return trimmed
		}
	}
	return ""
}
