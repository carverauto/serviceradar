package mqttemitter

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"strings"
	"testing"
	"time"
)

type capturedPublish struct {
	topic   string
	payload []byte
}

type capturedConnect struct {
	clientID string
	username string
	password string
}

func readMQTTString(r *bufio.Reader) (string, error) {
	var lenBuf [2]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return "", err
	}
	n := int(binary.BigEndian.Uint16(lenBuf[:]))
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return "", err
	}
	return string(buf), nil
}

func readRemainingLength(r *bufio.Reader) (int, error) {
	mult := 1
	val := 0
	for {
		b, err := r.ReadByte()
		if err != nil {
			return 0, err
		}
		val += int(b&0x7F) * mult
		if b&0x80 == 0 {
			return val, nil
		}
		mult *= 128
	}
}

func startMockMQTTBroker(t *testing.T, connects chan<- capturedConnect, publishes chan<- capturedPublish) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock mqtt broker: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleMockMQTTConn(conn, connects, publishes)
		}
	}()
	return ln.Addr().String()
}

func handleMockMQTTConn(conn net.Conn, connects chan<- capturedConnect, publishes chan<- capturedPublish) {
	defer func() { _ = conn.Close() }()
	r := bufio.NewReader(conn)
	for {
		pktType, err := r.ReadByte()
		if err != nil {
			return
		}
		remLen, err := readRemainingLength(r)
		if err != nil {
			return
		}
		body := make([]byte, remLen)
		if _, err := io.ReadFull(r, body); err != nil {
			return
		}
		br := bufio.NewReader(strings.NewReader(string(body)))
		switch pktType & 0xF0 {
		case mqttPacketConnect:
			_, _ = readMQTTString(br) // protocol name
			_, _ = br.ReadByte()      // level
			flags, _ := br.ReadByte()
			_, _ = br.Discard(2) // keepalive
			cid, _ := readMQTTString(br)
			var user, pass string
			if flags&0x80 != 0 {
				user, _ = readMQTTString(br)
			}
			if flags&0x40 != 0 {
				pass, _ = readMQTTString(br)
			}
			select {
			case connects <- capturedConnect{clientID: cid, username: user, password: pass}:
			default:
			}
			_, _ = conn.Write([]byte{mqttPacketConnAck, 0x02, 0x00, 0x00})
		case mqttPacketPublish:
			topic, err := readMQTTString(br)
			if err != nil {
				return
			}
			payload, _ := io.ReadAll(br)
			select {
			case publishes <- capturedPublish{topic: topic, payload: payload}:
			default:
			}
		case mqttPacketPingReq:
			_, _ = conn.Write([]byte{mqttPacketPingResp, 0x00})
		case mqttPacketDisconnect:
			return
		}
	}
}

func TestConfigFromEnvDisabledWhenBrokerUnset(t *testing.T) {
	t.Setenv("MQTT_BROKER_ADDR", "")
	cfg, err := ConfigFromEnv("demo-test", []string{"SYNTH-CAM-01"})
	if err != nil {
		t.Fatalf("ConfigFromEnv error: %v", err)
	}
	if cfg.Enabled() {
		t.Fatalf("expected emitter to be disabled when MQTT_BROKER_ADDR is empty")
	}
}

// MQTT 3.1.1 section 3.1.2.9 [MQTT-3.1.2-22]: if the User Name Flag is 0,
// the Password Flag MUST be 0.
func TestConfigFromEnvRejectsPasswordWithoutUsername(t *testing.T) {
	t.Setenv("MQTT_BROKER_ADDR", "broker.example.com:8883")
	t.Setenv("MQTT_USERNAME", "")
	t.Setenv("MQTT_USERNAME_FILE", "")
	t.Setenv("MQTT_PASSWORD", "secret")
	if _, err := ConfigFromEnv("demo-test", []string{"SYNTH-CAM-01"}); !errors.Is(err, errConfig) {
		t.Fatalf("expected config error for password without username, got %v", err)
	}
}

func TestEncodeConnectPacketRejectsPasswordWithoutUsername(t *testing.T) {
	if _, err := encodeConnectPacket("demo-client", "", "secret", 30); err == nil {
		t.Fatalf("expected CONNECT encoding to refuse a password without a username")
	}
}

func TestBuildEventProducesAxisMqttEventsCompatibleEnvelope(t *testing.T) {
	now := time.Date(2030, 5, 1, 12, 0, 0, 0, time.UTC)
	topic, raw, err := BuildEvent("mqtt/events/axis", "demo", "SYNTH-CAM-01", 0, now)
	if err != nil {
		t.Fatalf("BuildEvent: %v", err)
	}
	// AxisMqttEvents requires at least 6 dot-separated segments when NATS maps `/` -> `.`
	parts := strings.Split(topic, "/")
	if len(parts) < 6 {
		t.Fatalf("topic %q has %d segments, want >= 6", topic, len(parts))
	}
	if topic != "mqtt/events/axis/demo/SYNTH-CAM-01/vmd" {
		t.Fatalf("topic = %q, want mqtt/events/axis/demo/SYNTH-CAM-01/vmd", topic)
	}

	var decoded AxisEventPayload
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal payload: %v", err)
	}
	if decoded.APIVersion != "1.0" || decoded.Serial != "SYNTH-CAM-01" {
		t.Fatalf("unexpected header: %+v", decoded)
	}
	if decoded.Timestamp != now.UnixMilli() {
		t.Fatalf("timestamp = %d, want %d", decoded.Timestamp, now.UnixMilli())
	}
	if decoded.Topic == "" || len(decoded.Message.Source) == 0 || len(decoded.Message.Data) == 0 {
		t.Fatalf("incomplete Axis event envelope: %+v", decoded)
	}
}

func TestRunConnectsAuthenticatesAndPublishesAxisEvents(t *testing.T) {
	connects := make(chan capturedConnect, 4)
	publishes := make(chan capturedPublish, 8)
	addr := startMockMQTTBroker(t, connects, publishes)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cfg := Config{
		BrokerAddr:    addr,
		TopicPrefix:   "mqtt/events/axis",
		Site:          "demo",
		ClientID:      "demo-replayer-test",
		CameraSerials: []string{"SYNTH-CAM-01", "SYNTH-CAM-02"},
		Interval:      25 * time.Millisecond,
		DialTimeout:   2 * time.Second,
		KeepAlive:     30 * time.Second,
		Username:      "demo-mqtt-user",
		Password:      "synthetic-test-credential",
		TLSEnabled:    false,
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		Run(ctx, cfg, log.New(io.Discard, "", 0))
	}()

	select {
	case conn := <-connects:
		if conn.clientID != cfg.ClientID || conn.username != cfg.Username || conn.password != cfg.Password {
			t.Fatalf("unexpected CONNECT: %+v", conn)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for MQTT CONNECT")
	}

	seenSerials := map[string]bool{}
	for i := 0; i < 2; i++ {
		select {
		case pub := <-publishes:
			var decoded AxisEventPayload
			if err := json.Unmarshal(pub.payload, &decoded); err != nil {
				t.Fatalf("invalid JSON payload on %s: %v", pub.topic, err)
			}
			seenSerials[decoded.Serial] = true
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for publish %d", i)
		}
	}
	if !seenSerials["SYNTH-CAM-01"] || !seenSerials["SYNTH-CAM-02"] {
		t.Fatalf("expected events for both synthetic serials, got %v", seenSerials)
	}

	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("emitter did not stop cleanly on context cancel")
	}
}
