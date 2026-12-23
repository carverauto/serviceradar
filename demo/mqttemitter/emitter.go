// Package mqttemitter provides an opt-in, stdlib-only MQTT 3.1.1 publisher
// for demo camera replayers. It emits synthetic AXIS OS MQTT event JSON
// payloads matching ServiceRadar.EventWriter.Processors.AxisMqttEvents.
package mqttemitter

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"strconv"
	"strings"
	"time"
)

var errConfig = errors.New("configure mqttemitter")

const (
	defaultTopicPrefix = "mqtt/events/axis"
	defaultSite        = "demo"
	defaultInterval    = 15 * time.Second
	defaultKeepAlive   = 45 * time.Second
	maxBackoff         = 30 * time.Second
)

// Config controls opt-in synthetic Axis MQTT event emission.
// When BrokerAddr is empty, Enabled() returns false and Run is a no-op.
type Config struct {
	BrokerAddr            string
	TopicPrefix           string
	Site                  string
	ClientID              string
	CameraSerials         []string
	Interval              time.Duration
	DialTimeout           time.Duration
	KeepAlive             time.Duration
	Username              string
	Password              string
	TLSEnabled            bool
	TLSCAFile             string
	TLSCertFile           string
	TLSKeyFile            string
	TLSServerName         string
	TLSInsecureSkipVerify bool
}

// Enabled reports whether MQTT event emission is configured.
func (c Config) Enabled() bool {
	return strings.TrimSpace(c.BrokerAddr) != ""
}

// ConfigFromEnv reads opt-in MQTT emitter settings from environment variables.
// When MQTT_BROKER_ADDR is empty, an inactive Config is returned without error.
func ConfigFromEnv(defaultClientID string, defaultSerials []string) (Config, error) {
	brokerAddr := strings.TrimSpace(os.Getenv("MQTT_BROKER_ADDR"))
	if brokerAddr == "" {
		return Config{}, nil
	}

	intervalSec, err := envInt("MQTT_INTERVAL_SECONDS", int(defaultInterval/time.Second))
	if err != nil {
		return Config{}, err
	}
	if intervalSec < 1 {
		return Config{}, fmt.Errorf("%w: MQTT_INTERVAL_SECONDS must be >= 1", errConfig)
	}

	tlsEnabled, err := envBool("MQTT_TLS_ENABLED", true)
	if err != nil {
		return Config{}, err
	}
	insecureSkipVerify, err := envBool("MQTT_TLS_INSECURE_SKIP_VERIFY", false)
	if err != nil {
		return Config{}, err
	}

	username, err := secretValue("MQTT_USERNAME")
	if err != nil {
		return Config{}, err
	}
	password, err := secretValue("MQTT_PASSWORD")
	if err != nil {
		return Config{}, err
	}
	if password != "" && username == "" {
		return Config{}, fmt.Errorf("%w: MQTT_PASSWORD requires MQTT_USERNAME", errConfig)
	}

	serials := parseCSV(os.Getenv("MQTT_CAMERA_SERIALS"))
	if len(serials) == 0 {
		for _, s := range defaultSerials {
			if trimmed := strings.TrimSpace(s); trimmed != "" {
				serials = append(serials, trimmed)
			}
		}
	}
	if len(serials) == 0 {
		return Config{}, fmt.Errorf("%w: MQTT_CAMERA_SERIALS is required when no default camera serial is available", errConfig)
	}

	prefix := strings.Trim(strings.TrimSpace(os.Getenv("MQTT_TOPIC_PREFIX")), "/")
	if prefix == "" {
		prefix = defaultTopicPrefix
	}
	site := sanitizeSegment(strings.TrimSpace(os.Getenv("MQTT_SITE")))
	if site == "" {
		site = defaultSite
	}
	clientID := strings.TrimSpace(os.Getenv("MQTT_CLIENT_ID"))
	if clientID == "" {
		clientID = defaultClientID
	}

	return Config{
		BrokerAddr:            brokerAddr,
		TopicPrefix:           prefix,
		Site:                  site,
		ClientID:              clientID,
		CameraSerials:         serials,
		Interval:              time.Duration(intervalSec) * time.Second,
		DialTimeout:           10 * time.Second,
		KeepAlive:             defaultKeepAlive,
		Username:              username,
		Password:              password,
		TLSEnabled:            tlsEnabled,
		TLSCAFile:             strings.TrimSpace(os.Getenv("MQTT_TLS_CA_FILE")),
		TLSCertFile:           strings.TrimSpace(os.Getenv("MQTT_TLS_CERT_FILE")),
		TLSKeyFile:            strings.TrimSpace(os.Getenv("MQTT_TLS_KEY_FILE")),
		TLSServerName:         strings.TrimSpace(os.Getenv("MQTT_TLS_SERVER_NAME")),
		TLSInsecureSkipVerify: insecureSkipVerify,
	}, nil
}

type syntheticEventTemplate struct {
	slug   string
	topic  string
	source map[string]string
	data   map[string]string
}

var syntheticEventTemplates = []syntheticEventTemplate{
	{
		slug:   "vmd",
		topic:  "tnsaxis:CameraApplicationPlatform/VMD/Camera1Profile1",
		source: map[string]string{"channel": "1"},
		data:   map[string]string{"active": "1"},
	},
	{
		slug:   "motion",
		topic:  "tns1:VideoSource/MotionAlarm",
		source: map[string]string{"Source": "1"},
		data:   map[string]string{"State": "true"},
	},
	{
		slug:   "objectanalytics",
		topic:  "tnsaxis:CameraApplicationPlatform/ObjectAnalytics/Device1Scenario1",
		source: map[string]string{"scenario": "1"},
		data:   map[string]string{"active": "1", "classTypes": "human"},
	},
	{
		slug:   "digitalinput",
		topic:  "tns1:Device/Trigger/DigitalInput",
		source: map[string]string{"InputToken": "0"},
		data:   map[string]string{"LogicalState": "true"},
	},
	{
		slug:   "vmd_clear",
		topic:  "tnsaxis:CameraApplicationPlatform/VMD/Camera1Profile1",
		source: map[string]string{"channel": "1"},
		data:   map[string]string{"active": "0"},
	},
}

// AxisEventPayload is the synthetic AXIS OS MQTT JSON envelope parsed by
// ServiceRadar.EventWriter.Processors.AxisMqttEvents.
type AxisEventPayload struct {
	APIVersion string               `json:"apiVersion"`
	Topic      string               `json:"topic"`
	Timestamp  int64                `json:"timestamp"`
	Serial     string               `json:"serial"`
	Message    AxisEventMessageBody `json:"message"`
}

// AxisEventMessageBody carries source and data maps for one Axis event.
type AxisEventMessageBody struct {
	Source map[string]string `json:"source"`
	Key    map[string]string `json:"key"`
	Data   map[string]string `json:"data"`
}

// BuildEvent constructs the MQTT topic and JSON payload for tick seq and serial.
// Topic format: <prefix>/<site>/<serial>/<event_slug>, which NATS maps to
// `mqtt.events.axis.<site>.<camera_id>.<event_slug>`.
func BuildEvent(prefix, site, serial string, seq uint64, now time.Time) (string, []byte, error) {
	tmpl := syntheticEventTemplates[seq%uint64(len(syntheticEventTemplates))]
	cleanPrefix := strings.Trim(strings.TrimSpace(prefix), "/")
	if cleanPrefix == "" {
		cleanPrefix = defaultTopicPrefix
	}
	cleanSite := sanitizeSegment(site)
	if cleanSite == "" {
		cleanSite = defaultSite
	}
	cleanSerial := sanitizeSegment(serial)
	if cleanSerial == "" {
		return "", nil, errors.New("camera serial must not be empty")
	}

	source := make(map[string]string, len(tmpl.source))
	for k, v := range tmpl.source {
		source[k] = v
	}
	data := make(map[string]string, len(tmpl.data)+1)
	for k, v := range tmpl.data {
		data[k] = v
	}
	data["seq"] = strconv.FormatUint(seq, 10)

	payload := AxisEventPayload{
		APIVersion: "1.0",
		Topic:      tmpl.topic,
		Timestamp:  now.UTC().UnixMilli(),
		Serial:     serial,
		Message: AxisEventMessageBody{
			Source: source,
			Key:    map[string]string{},
			Data:   data,
		},
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", nil, err
	}
	mqttTopic := fmt.Sprintf("%s/%s/%s/%s", cleanPrefix, cleanSite, cleanSerial, tmpl.slug)
	return mqttTopic, raw, nil
}

// Run emits synthetic Axis MQTT events until ctx is cancelled. Connection
// failures are logged and retried with bounded backoff so broker outages never
// crash the host replayer.
func Run(ctx context.Context, cfg Config, logger *log.Logger) {
	if !cfg.Enabled() {
		return
	}
	if cfg.Interval <= 0 {
		cfg.Interval = defaultInterval
	}
	if logger == nil {
		logger = log.New(os.Stdout, "mqttemitter: ", log.LstdFlags)
	}
	logger.Printf("starting synthetic Axis MQTT emitter broker=%s tls=%t prefix=%s site=%s cameras=%d interval=%s",
		cfg.BrokerAddr, cfg.TLSEnabled, cfg.TopicPrefix, cfg.Site, len(cfg.CameraSerials), cfg.Interval)

	var (
		seq     uint64
		backoff = time.Second
	)
	for ctx.Err() == nil {
		conn, err := dialMQTT(ctx, cfg)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			logger.Printf("mqtt connect failed (retry in %s): %v", backoff, err)
			if !sleepCtx(ctx, backoff) {
				return
			}
			backoff = min(backoff*2, maxBackoff)
			continue
		}

		connectedAt := time.Now()
		logger.Printf("connected to MQTT broker %s (client_id=%s)", cfg.BrokerAddr, cfg.ClientID)
		err = emitLoop(ctx, conn, cfg, &seq, logger)
		conn.close()
		if ctx.Err() != nil {
			return
		}
		if time.Since(connectedAt) >= maxBackoff {
			backoff = time.Second
		}
		if err != nil {
			logger.Printf("mqtt connection lost (retry in %s): %v", backoff, err)
			if !sleepCtx(ctx, backoff) {
				return
			}
			backoff = min(backoff*2, maxBackoff)
		}
	}
}

func emitLoop(ctx context.Context, conn *mqttConn, cfg Config, seq *uint64, logger *log.Logger) error {
	publishNext := func() error {
		serial := cfg.CameraSerials[*seq%uint64(len(cfg.CameraSerials))]
		topic, payload, err := BuildEvent(cfg.TopicPrefix, cfg.Site, serial, *seq, time.Now())
		if err != nil {
			return err
		}
		if err := conn.publishQoS0(topic, payload); err != nil {
			return err
		}
		*seq++
		return nil
	}

	if err := publishNext(); err != nil {
		return err
	}

	ticker := time.NewTicker(cfg.Interval)
	defer ticker.Stop()

	keepAliveInterval := cfg.KeepAlive / 2
	if keepAliveInterval < 10*time.Second {
		keepAliveInterval = 10 * time.Second
	}
	pingTicker := time.NewTicker(keepAliveInterval)
	defer pingTicker.Stop()

	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := publishNext(); err != nil {
				return err
			}
		case <-pingTicker.C:
			if err := conn.ping(); err != nil {
				logger.Printf("mqtt ping failed: %v", err)
				return err
			}
		}
	}
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

func parseCSV(raw string) []string {
	var out []string
	for _, part := range strings.Split(raw, ",") {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func sanitizeSegment(raw string) string {
	cleaned := strings.TrimSpace(raw)
	cleaned = strings.ReplaceAll(cleaned, "/", "_")
	cleaned = strings.ReplaceAll(cleaned, ".", "_")
	cleaned = strings.ReplaceAll(cleaned, " ", "_")
	return cleaned
}

func envInt(key string, fallback int) (int, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil {
		return 0, fmt.Errorf("%w: invalid %s=%q", errConfig, key, raw)
	}
	return v, nil
}

func envBool(key string, fallback bool) (bool, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.ParseBool(raw)
	if err != nil {
		return false, fmt.Errorf("%w: invalid %s=%q", errConfig, key, raw)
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
