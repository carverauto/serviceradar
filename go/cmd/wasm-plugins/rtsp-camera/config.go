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

type rtspError string

func (e rtspError) Error() string { return string(e) }

const (
	errMissingConfig     rtspError = "rtsp-camera: missing target host or cameras configuration"
	errInvalidStreamPath rtspError = "rtsp-camera: stream_path must not be empty"
	errRTSPStreamIdle    rtspError = "rtsp stream idle"
	errSourceNotFound    rtspError = "rtsp camera or profile not found"
)

type Config struct {
	Host               string              `json:"host"`
	RTSPScheme         string              `json:"rtsp_scheme"`
	RTSPPort           int                 `json:"rtsp_port"`
	StreamPath         string              `json:"stream_path"`
	SubStreamPath      string              `json:"sub_stream_path"`
	ProfileName        string              `json:"profile_name"`
	SubProfileName     string              `json:"sub_profile_name"`
	CameraID           string              `json:"camera_id"`
	DisplayName        string              `json:"display_name"`
	Vendor             string              `json:"vendor"`
	Username           string              `json:"username"`
	Password           string              `json:"password"`
	InsecureSkipVerify bool                `json:"insecure_skip_verify"`
	Timeout            string              `json:"timeout"`
	TimeoutMS          int                 `json:"timeout_ms"`
	Cameras            []CameraConfigEntry `json:"cameras"`

	targetItems []pluginInputItem
}

type CameraConfigEntry struct {
	ID            string               `json:"id"`
	DeviceUID     string               `json:"device_uid"`
	DisplayName   string               `json:"display_name"`
	Host          string               `json:"host"`
	RTSPScheme    string               `json:"rtsp_scheme"`
	RTSPPort      int                  `json:"rtsp_port"`
	StreamPath    string               `json:"stream_path"`
	SubStreamPath string               `json:"sub_stream_path"`
	Profiles      []ProfileConfigEntry `json:"profiles"`
}

type ProfileConfigEntry struct {
	ProfileName     string `json:"profile_name"`
	VendorProfileID string `json:"vendor_profile_id"`
	StreamPath      string `json:"stream_path"`
	CodecHint       string `json:"codec_hint"`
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

type resolvedCamera struct {
	CameraID           string
	DeviceUID          string
	DisplayName        string
	Vendor             string
	Host               string
	IP                 string
	RTSPScheme         string
	RTSPPort           int
	Username           string
	Password           string
	InsecureSkipVerify bool
	MAC                string
	Serial             string
	Profiles           []resolvedProfile
}

type resolvedProfile struct {
	ProfileName     string
	VendorProfileID string
	StreamPath      string
	CodecHint       string
}

func defaultConfig() Config {
	return Config{
		RTSPScheme:     "rtsp",
		RTSPPort:       554,
		StreamPath:     "/stream1",
		ProfileName:    "main",
		SubProfileName: "sub",
		Vendor:         "rtsp",
		Timeout:        "10s",
	}
}

func decodeConfig(raw []byte) (Config, error) {
	cfg := defaultConfig()
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return cfg, nil
	}

	var env pluginInputsEnvelope
	if err := json.Unmarshal(raw, &env); err == nil && env.Schema == "serviceradar.plugin_inputs.v1" {
		if len(strings.TrimSpace(string(env.Template))) > 0 {
			if err := json.Unmarshal(env.Template, &cfg); err != nil {
				return cfg, fmt.Errorf("decode template config: %w", err)
			}
		}
		for _, input := range env.Inputs {
			cfg.targetItems = append(cfg.targetItems, input.Items...)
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
	cfg.RTSPScheme = normalizeRTSPScheme(cfg.RTSPScheme)
	if cfg.RTSPPort <= 0 || cfg.RTSPPort > 65535 {
		if cfg.RTSPScheme == "rtsps" {
			cfg.RTSPPort = 322
		} else {
			cfg.RTSPPort = 554
		}
	}
	cfg.StreamPath = normalizeStreamPath(cfg.StreamPath)
	if strings.TrimSpace(cfg.SubStreamPath) != "" {
		cfg.SubStreamPath = normalizeStreamPath(cfg.SubStreamPath)
	}
	cfg.ProfileName = strings.TrimSpace(cfg.ProfileName)
	if cfg.ProfileName == "" {
		cfg.ProfileName = "main"
	}
	cfg.SubProfileName = strings.TrimSpace(cfg.SubProfileName)
	if cfg.SubProfileName == "" {
		cfg.SubProfileName = "sub"
	}
	cfg.Vendor = strings.ToLower(strings.TrimSpace(cfg.Vendor))
	if cfg.Vendor == "" {
		cfg.Vendor = "rtsp"
	}
	cfg.CameraID = strings.TrimSpace(cfg.CameraID)
	cfg.DisplayName = strings.TrimSpace(cfg.DisplayName)
	cfg.Username = strings.TrimSpace(cfg.Username)
}

func normalizeRTSPScheme(scheme string) string {
	switch strings.ToLower(strings.TrimSpace(scheme)) {
	case "rtsps":
		return "rtsps"
	default:
		return "rtsp"
	}
}

func normalizeStreamPath(path string) string {
	p := strings.TrimSpace(path)
	if p == "" {
		return ""
	}
	if !strings.HasPrefix(p, "/") {
		return "/" + p
	}
	return p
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
	return 10 * time.Second
}

func (c Config) resolveTargets() ([]resolvedCamera, error) {
	if len(c.Cameras) > 0 {
		out := make([]resolvedCamera, 0, len(c.Cameras))
		for i, entry := range c.Cameras {
			host := strings.TrimSpace(entry.Host)
			if host == "" {
				host = c.Host
			}
			if host == "" {
				return nil, errMissingConfig
			}

			scheme := c.RTSPScheme
			if strings.TrimSpace(entry.RTSPScheme) != "" {
				scheme = normalizeRTSPScheme(entry.RTSPScheme)
			}
			port := c.RTSPPort
			if entry.RTSPPort > 0 && entry.RTSPPort <= 65535 {
				port = entry.RTSPPort
			}

			profiles := buildProfilesForEntry(c, entry)
			if len(profiles) == 0 {
				return nil, errInvalidStreamPath
			}

			camID := strings.TrimSpace(entry.ID)
			if camID == "" {
				camID = deriveCameraID(host, port, profiles[0].StreamPath, i)
			}
			deviceUID := strings.TrimSpace(entry.DeviceUID)
			if deviceUID == "" {
				deviceUID = "rtsp:" + camID
			}
			displayName := strings.TrimSpace(entry.DisplayName)
			if displayName == "" {
				displayName = camID
			}

			out = append(out, resolvedCamera{
				CameraID:           camID,
				DeviceUID:          deviceUID,
				DisplayName:        displayName,
				Vendor:             c.Vendor,
				Host:               host,
				IP:                 literalIPOrEmpty(host),
				RTSPScheme:         scheme,
				RTSPPort:           port,
				Username:           c.Username,
				Password:           c.Password,
				InsecureSkipVerify: c.InsecureSkipVerify,
				Profiles:           profiles,
			})
		}
		return out, nil
	}

	if len(c.targetItems) > 0 {
		out := make([]resolvedCamera, 0, len(c.targetItems))
		for i, item := range c.targetItems {
			host := firstNonEmpty(item.IP, item.DeviceIP, item.Host, item.Hostname, item.Name)
			if host == "" {
				continue
			}
			profiles := buildDefaultProfiles(c)
			if len(profiles) == 0 {
				return nil, errInvalidStreamPath
			}
			camID := firstNonEmpty(item.Serial, item.MAC, item.DeviceUID, item.UID, item.DeviceID, host)
			deviceUID := firstNonEmpty(item.DeviceUID, item.UID, item.DeviceID, "rtsp:"+camID)
			displayName := firstNonEmpty(item.Name, item.Hostname, host, fmt.Sprintf("RTSP Camera %d", i+1))
			out = append(out, resolvedCamera{
				CameraID:           camID,
				DeviceUID:          deviceUID,
				DisplayName:        displayName,
				Vendor:             c.Vendor,
				Host:               host,
				IP:                 firstNonEmpty(literalIPOrEmpty(item.IP), literalIPOrEmpty(item.DeviceIP), literalIPOrEmpty(host)),
				RTSPScheme:         c.RTSPScheme,
				RTSPPort:           c.RTSPPort,
				Username:           c.Username,
				Password:           c.Password,
				InsecureSkipVerify: c.InsecureSkipVerify,
				MAC:                strings.TrimSpace(item.MAC),
				Serial:             strings.TrimSpace(item.Serial),
				Profiles:           profiles,
			})
		}
		if len(out) > 0 {
			return out, nil
		}
	}

	if c.Host == "" {
		return nil, errMissingConfig
	}

	profiles := buildDefaultProfiles(c)
	if len(profiles) == 0 {
		return nil, errInvalidStreamPath
	}

	camID := c.CameraID
	if camID == "" {
		camID = deriveCameraID(c.Host, c.RTSPPort, profiles[0].StreamPath, 0)
	}
	displayName := c.DisplayName
	if displayName == "" {
		displayName = c.Host
	}

	return []resolvedCamera{{
		CameraID:           camID,
		DeviceUID:          "rtsp:" + camID,
		DisplayName:        displayName,
		Vendor:             c.Vendor,
		Host:               c.Host,
		IP:                 literalIPOrEmpty(c.Host),
		RTSPScheme:         c.RTSPScheme,
		RTSPPort:           c.RTSPPort,
		Username:           c.Username,
		Password:           c.Password,
		InsecureSkipVerify: c.InsecureSkipVerify,
		Profiles:           profiles,
	}}, nil
}

func buildProfilesForEntry(cfg Config, entry CameraConfigEntry) []resolvedProfile {
	if len(entry.Profiles) > 0 {
		out := make([]resolvedProfile, 0, len(entry.Profiles))
		for i, p := range entry.Profiles {
			path := normalizeStreamPath(p.StreamPath)
			if path == "" {
				continue
			}
			name := strings.TrimSpace(p.ProfileName)
			if name == "" {
				if i == 0 {
					name = cfg.ProfileName
				} else {
					name = fmt.Sprintf("profile-%d", i+1)
				}
			}
			vpid := strings.TrimSpace(p.VendorProfileID)
			if vpid == "" {
				vpid = name
			}
			codec := strings.ToLower(strings.TrimSpace(p.CodecHint))
			if codec == "" {
				codec = "h264"
			}
			out = append(out, resolvedProfile{
				ProfileName:     name,
				VendorProfileID: vpid,
				StreamPath:      path,
				CodecHint:       codec,
			})
		}
		return out
	}

	primaryPath := normalizeStreamPath(entry.StreamPath)
	if primaryPath == "" {
		primaryPath = cfg.StreamPath
	}
	subPath := normalizeStreamPath(entry.SubStreamPath)
	if subPath == "" {
		subPath = cfg.SubStreamPath
	}

	var out []resolvedProfile
	if primaryPath != "" {
		out = append(out, resolvedProfile{
			ProfileName:     cfg.ProfileName,
			VendorProfileID: cfg.ProfileName,
			StreamPath:      primaryPath,
			CodecHint:       "h264",
		})
	}
	if subPath != "" && subPath != primaryPath {
		out = append(out, resolvedProfile{
			ProfileName:     cfg.SubProfileName,
			VendorProfileID: cfg.SubProfileName,
			StreamPath:      subPath,
			CodecHint:       "h264",
		})
	}
	return out
}

func buildDefaultProfiles(cfg Config) []resolvedProfile {
	return buildProfilesForEntry(cfg, CameraConfigEntry{
		StreamPath:    cfg.StreamPath,
		SubStreamPath: cfg.SubStreamPath,
	})
}

func deriveCameraID(host string, port int, path string, index int) string {
	cleanPath := strings.Trim(strings.TrimSpace(path), "/")
	if cleanPath != "" && cleanPath != "stream1" {
		sanitized := strings.ReplaceAll(cleanPath, "/", "-")
		return fmt.Sprintf("%s-%s", host, sanitized)
	}
	if port != 554 && port != 322 {
		return fmt.Sprintf("%s-%d", host, port)
	}
	if host != "" {
		return host
	}
	return fmt.Sprintf("rtsp-%d", index+1)
}

func buildRTSPOrigin(scheme, host string, port int) string {
	hostPort := host
	if (scheme == "rtsp" && port != 554) || (scheme == "rtsps" && port != 322) {
		hostPort = net.JoinHostPort(host, strconv.Itoa(port))
	} else if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
		hostPort = "[" + host + "]"
	}
	return scheme + "://" + hostPort
}

func buildRTSPSourceURL(scheme, host string, port int, path, username, password string) string {
	u := &url.URL{
		Scheme: scheme,
		Host:   net.JoinHostPort(host, strconv.Itoa(port)),
		Path:   normalizeStreamPath(path),
	}
	if (scheme == "rtsp" && port == 554) || (scheme == "rtsps" && port == 322) {
		if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
			u.Host = "[" + host + "]"
		} else {
			u.Host = host
		}
	}
	if username != "" {
		if password != "" {
			u.User = url.UserPassword(username, password)
		} else {
			u.User = url.User(username)
		}
	}
	return u.String()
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
