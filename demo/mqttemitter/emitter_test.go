package mqttemitter

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"os"
	"path/filepath"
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

func TestRunUsesTLSWithCustomCAAndMTLS(t *testing.T) {
	dir := t.TempDir()

	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate CA key: %v", err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "synthetic-mqtt-ca"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("create CA cert: %v", err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatalf("parse CA cert: %v", err)
	}
	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	caFile := filepath.Join(dir, "ca.pem")
	if err := os.WriteFile(caFile, caPEM, 0o600); err != nil {
		t.Fatalf("write CA cert: %v", err)
	}

	issueCert := func(serial int64, cn string, eku x509.ExtKeyUsage, ips []net.IP) (tls.Certificate, string, string) {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatalf("generate %s key: %v", cn, err)
		}
		tmpl := &x509.Certificate{
			SerialNumber: big.NewInt(serial),
			Subject:      pkix.Name{CommonName: cn},
			NotBefore:    time.Now().Add(-time.Hour),
			NotAfter:     time.Now().Add(time.Hour),
			KeyUsage:     x509.KeyUsageDigitalSignature,
			ExtKeyUsage:  []x509.ExtKeyUsage{eku},
			IPAddresses:  ips,
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &key.PublicKey, caKey)
		if err != nil {
			t.Fatalf("create %s cert: %v", cn, err)
		}
		keyDER, err := x509.MarshalECPrivateKey(key)
		if err != nil {
			t.Fatalf("marshal %s key: %v", cn, err)
		}
		certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
		keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
		certPath := filepath.Join(dir, cn+".crt")
		keyPath := filepath.Join(dir, cn+".key")
		if err := os.WriteFile(certPath, certPEM, 0o600); err != nil {
			t.Fatalf("write %s cert: %v", cn, err)
		}
		if err := os.WriteFile(keyPath, keyPEM, 0o600); err != nil {
			t.Fatalf("write %s key: %v", cn, err)
		}
		pair, err := tls.X509KeyPair(certPEM, keyPEM)
		if err != nil {
			t.Fatalf("load %s keypair: %v", cn, err)
		}
		return pair, certPath, keyPath
	}

	serverPair, _, _ := issueCert(2, "mqtt-broker", x509.ExtKeyUsageServerAuth, []net.IP{net.ParseIP("127.0.0.1")})
	_, clientCertPath, clientKeyPath := issueCert(3, "mqtt-emitter", x509.ExtKeyUsageClientAuth, nil)

	caPool := x509.NewCertPool()
	caPool.AppendCertsFromPEM(caPEM)
	serverTLS := &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{serverPair},
		ClientAuth:   tls.RequireAndVerifyClientCert,
		ClientCAs:    caPool,
	}

	ln, err := tls.Listen("tcp", "127.0.0.1:0", serverTLS)
	if err != nil {
		t.Fatalf("listen mTLS mock broker: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	connects := make(chan capturedConnect, 4)
	publishes := make(chan capturedPublish, 8)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleMockMQTTConn(conn, connects, publishes)
		}
	}()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cfg := Config{
		BrokerAddr:    ln.Addr().String(),
		TopicPrefix:   "mqtt/events/axis",
		Site:          "demo",
		ClientID:      "demo-mtls-test",
		CameraSerials: []string{"SYNTH-MTLS-01"},
		Interval:      50 * time.Millisecond,
		DialTimeout:   2 * time.Second,
		KeepAlive:     30 * time.Second,
		TLSEnabled:    true,
		TLSCAFile:     caFile,
		TLSCertFile:   clientCertPath,
		TLSKeyFile:    clientKeyPath,
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		Run(ctx, cfg, log.New(io.Discard, "", 0))
	}()

	select {
	case conn := <-connects:
		if conn.clientID != cfg.ClientID {
			t.Fatalf("unexpected mTLS CONNECT clientID: %+v", conn)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for mTLS MQTT CONNECT")
	}

	select {
	case pub := <-publishes:
		if pub.topic != "mqtt/events/axis/demo/SYNTH-MTLS-01/vmd" {
			t.Fatalf("unexpected mTLS topic: %q", pub.topic)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for mTLS MQTT PUBLISH")
	}

	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("mTLS emitter did not stop cleanly on context cancel")
	}
}

func TestRunExponentialBackoffWhenBrokerDropsAfterConnect(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen drop broker: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	connectTimes := make(chan time.Time, 8)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer func() { _ = c.Close() }()
				r := bufio.NewReader(c)
				pktType, err := r.ReadByte()
				if err != nil || pktType&0xF0 != mqttPacketConnect {
					return
				}
				remLen, err := readRemainingLength(r)
				if err != nil {
					return
				}
				if _, err := io.CopyN(io.Discard, r, int64(remLen)); err != nil {
					return
				}
				connectTimes <- time.Now()
				_, _ = c.Write([]byte{mqttPacketConnAck, 0x02, 0x00, 0x00})
				// Immediately drop the connection as a broker does on publish-ACL denial
				// after accepting CONNECT, forcing emitLoop to fail on subsequent write/ping.
				_, _ = r.ReadByte()
			}(conn)
		}
	}()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cfg := Config{
		BrokerAddr:    ln.Addr().String(),
		TopicPrefix:   "mqtt/events/axis",
		Site:          "demo",
		ClientID:      "demo-backoff-test",
		CameraSerials: []string{"SYNTH-BACKOFF-01"},
		Interval:      25 * time.Millisecond,
		DialTimeout:   time.Second,
		KeepAlive:     20 * time.Second,
		TLSEnabled:    false,
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		Run(ctx, cfg, log.New(io.Discard, "", 0))
	}()

	times := make([]time.Time, 0, 3)
	deadline := time.After(6 * time.Second)
	for len(times) < 3 {
		select {
		case ts := <-connectTimes:
			times = append(times, ts)
		case <-deadline:
			t.Fatalf("timed out waiting for 3 reconnect attempts, got %d", len(times))
		}
	}

	gap1 := times[1].Sub(times[0])
	gap2 := times[2].Sub(times[1])
	// First backoff is ~1s; second must double to ~2s rather than resetting to 1s.
	if gap2 < 1700*time.Millisecond || gap2 <= gap1 {
		t.Fatalf("expected exponential backoff after immediate post-CONNECT drop: gap1=%s gap2=%s", gap1, gap2)
	}

	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("emitter did not stop cleanly on context cancel")
	}
}
