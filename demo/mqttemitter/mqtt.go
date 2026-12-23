package mqttemitter

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"time"
)

const (
	mqttPacketConnect    byte = 0x10
	mqttPacketConnAck    byte = 0x20
	mqttPacketPublish    byte = 0x30
	mqttPacketPingReq    byte = 0xC0
	mqttPacketPingResp   byte = 0xD0
	mqttPacketDisconnect byte = 0xE0
)

type mqttConn struct {
	netConn net.Conn
	reader  *bufio.Reader
	timeout time.Duration
}

func dialMQTT(ctx context.Context, cfg Config) (*mqttConn, error) {
	dialTimeout := cfg.DialTimeout
	if dialTimeout <= 0 {
		dialTimeout = 10 * time.Second
	}
	dialer := &net.Dialer{Timeout: dialTimeout}

	var (
		conn net.Conn
		err  error
	)
	if cfg.TLSEnabled {
		tlsCfg, tlsErr := buildTLSConfig(cfg)
		if tlsErr != nil {
			return nil, tlsErr
		}
		tlsDialer := &tls.Dialer{NetDialer: dialer, Config: tlsCfg}
		conn, err = tlsDialer.DialContext(ctx, "tcp", cfg.BrokerAddr)
	} else {
		conn, err = dialer.DialContext(ctx, "tcp", cfg.BrokerAddr)
	}
	if err != nil {
		return nil, fmt.Errorf("dial mqtt broker %s: %w", cfg.BrokerAddr, err)
	}

	mc := &mqttConn{
		netConn: conn,
		reader:  bufio.NewReader(conn),
		timeout: dialTimeout,
	}
	if err := mc.handshake(cfg); err != nil {
		_ = conn.Close()
		return nil, err
	}
	return mc, nil
}

func buildTLSConfig(cfg Config) (*tls.Config, error) {
	host, _, err := net.SplitHostPort(cfg.BrokerAddr)
	if err != nil {
		host = cfg.BrokerAddr
	}
	serverName := cfg.TLSServerName
	if serverName == "" {
		serverName = host
	}
	tlsCfg := &tls.Config{
		MinVersion:         tls.VersionTLS12,
		ServerName:         serverName,
		InsecureSkipVerify: cfg.TLSInsecureSkipVerify, //nolint:gosec // Explicit opt-in for lab/demo brokers
	}

	if cfg.TLSCAFile != "" {
		pemBytes, err := os.ReadFile(cfg.TLSCAFile)
		if err != nil {
			return nil, fmt.Errorf("read MQTT_TLS_CA_FILE: %w", err)
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pemBytes) {
			return nil, errors.New("parse MQTT_TLS_CA_FILE: no valid PEM certificates found")
		}
		tlsCfg.RootCAs = pool
	}

	if cfg.TLSCertFile != "" || cfg.TLSKeyFile != "" {
		if cfg.TLSCertFile == "" || cfg.TLSKeyFile == "" {
			return nil, errors.New("both MQTT_TLS_CERT_FILE and MQTT_TLS_KEY_FILE are required for mTLS")
		}
		cert, err := tls.LoadX509KeyPair(cfg.TLSCertFile, cfg.TLSKeyFile)
		if err != nil {
			return nil, fmt.Errorf("load MQTT client keypair: %w", err)
		}
		tlsCfg.Certificates = []tls.Certificate{cert}
	}

	return tlsCfg, nil
}

func (c *mqttConn) handshake(cfg Config) error {
	keepalive := uint16(60)
	if sec := int(cfg.KeepAlive / time.Second); sec > 0 && sec <= 65535 {
		keepalive = uint16(sec)
	}
	packet, err := encodeConnectPacket(cfg.ClientID, cfg.Username, cfg.Password, keepalive)
	if err != nil {
		return err
	}
	if err := c.writePacket(packet); err != nil {
		return fmt.Errorf("send MQTT CONNECT: %w", err)
	}

	_ = c.netConn.SetReadDeadline(time.Now().Add(c.timeout))
	defer func() { _ = c.netConn.SetReadDeadline(time.Time{}) }()

	var header [4]byte
	if _, err := io.ReadFull(c.reader, header[:]); err != nil {
		return fmt.Errorf("read MQTT CONNACK: %w", err)
	}
	if header[0] != mqttPacketConnAck || header[1] != 0x02 {
		return fmt.Errorf("unexpected MQTT CONNACK header: 0x%02x len=%d", header[0], header[1])
	}
	if header[3] != 0x00 {
		return fmt.Errorf("MQTT broker rejected CONNECT with return code %d", header[3])
	}
	return nil
}

func (c *mqttConn) publishQoS0(topic string, payload []byte) error {
	packet, err := encodePublishQoS0(topic, payload)
	if err != nil {
		return err
	}
	return c.writePacket(packet)
}

func (c *mqttConn) ping() error {
	if err := c.writePacket([]byte{mqttPacketPingReq, 0x00}); err != nil {
		return err
	}
	_ = c.netConn.SetReadDeadline(time.Now().Add(c.timeout))
	defer func() { _ = c.netConn.SetReadDeadline(time.Time{}) }()

	var resp [2]byte
	if _, err := io.ReadFull(c.reader, resp[:]); err != nil {
		return fmt.Errorf("read MQTT PINGRESP: %w", err)
	}
	if resp[0] != mqttPacketPingResp || resp[1] != 0x00 {
		return fmt.Errorf("unexpected MQTT PINGRESP: 0x%02x 0x%02x", resp[0], resp[1])
	}
	return nil
}

func (c *mqttConn) close() {
	_ = c.netConn.SetWriteDeadline(time.Now().Add(2 * time.Second))
	_, _ = c.netConn.Write([]byte{mqttPacketDisconnect, 0x00})
	_ = c.netConn.Close()
}

func (c *mqttConn) writePacket(packet []byte) error {
	_ = c.netConn.SetWriteDeadline(time.Now().Add(c.timeout))
	defer func() { _ = c.netConn.SetWriteDeadline(time.Time{}) }()
	_, err := c.netConn.Write(packet)
	return err
}

func encodeConnectPacket(clientID, username, password string, keepalive uint16) ([]byte, error) {
	if password != "" && username == "" {
		return nil, errors.New("mqtt password requires a username")
	}
	var body bytes.Buffer
	// Variable header: Protocol Name "MQTT", Protocol Level 4 (MQTT 3.1.1)
	if err := writeMQTTString(&body, "MQTT"); err != nil {
		return nil, err
	}
	body.WriteByte(0x04)

	var flags byte = 0x02 // Clean Session
	if username != "" {
		flags |= 0x80
	}
	if password != "" {
		flags |= 0x40
	}
	body.WriteByte(flags)

	var ka [2]byte
	binary.BigEndian.PutUint16(ka[:], keepalive)
	body.Write(ka[:])

	// Payload: Client Identifier, optional Username, optional Password
	if err := writeMQTTString(&body, clientID); err != nil {
		return nil, err
	}
	if username != "" {
		if err := writeMQTTString(&body, username); err != nil {
			return nil, err
		}
	}
	if password != "" {
		if err := writeMQTTString(&body, password); err != nil {
			return nil, err
		}
	}

	return wrapFixedHeader(mqttPacketConnect, body.Bytes())
}

func encodePublishQoS0(topic string, payload []byte) ([]byte, error) {
	if topic == "" {
		return nil, errors.New("mqtt topic must not be empty")
	}
	var body bytes.Buffer
	if err := writeMQTTString(&body, topic); err != nil {
		return nil, err
	}
	body.Write(payload)
	return wrapFixedHeader(mqttPacketPublish, body.Bytes())
}

func writeMQTTString(dst *bytes.Buffer, s string) error {
	if len(s) > 65535 {
		return fmt.Errorf("mqtt string length %d exceeds 65535", len(s))
	}
	var length [2]byte
	binary.BigEndian.PutUint16(length[:], uint16(len(s)))
	dst.Write(length[:])
	dst.WriteString(s)
	return nil
}

func wrapFixedHeader(packetType byte, body []byte) ([]byte, error) {
	remLen, err := encodeRemainingLength(len(body))
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, 1+len(remLen)+len(body))
	out = append(out, packetType)
	out = append(out, remLen...)
	out = append(out, body...)
	return out, nil
}

func encodeRemainingLength(n int) ([]byte, error) {
	if n < 0 || n > 268_435_455 {
		return nil, fmt.Errorf("mqtt remaining length %d out of range", n)
	}
	var out []byte
	for {
		encoded := byte(n % 128)
		n /= 128
		if n > 0 {
			encoded |= 0x80
		}
		out = append(out, encoded)
		if n == 0 {
			break
		}
	}
	return out, nil
}
