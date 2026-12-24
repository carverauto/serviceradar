/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package agent

import (
	"context"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

const (
	cameraEventsDialTimeout  = 10 * time.Second
	cameraEventsWriteTimeout = 10 * time.Second
	// A device that answers no ping for this long is gone.
	cameraEventsPingInterval = 30 * time.Second
	cameraEventsDeadAfter    = 75 * time.Second

	cameraEventsRetryBase = time.Second
	cameraEventsRetryMax  = time.Minute
	// A refused login is repeated rarely: devices lock accounts out.
	cameraEventsRefusedRetry = 5 * time.Minute

	maxCameraEventBytes = 64 * 1024
)

type cameraEventDevice struct {
	id       string
	url      *url.URL // nil when there is nothing to connect to
	insecure bool
	locator  string

	// state is the plugin's note about the device. It belongs to the device's
	// goroutine while it connects and to the dispatcher while messages of the
	// device are queued; flush is the handover.
	state string

	mu        sync.Mutex
	conn      *websocket.Conn
	connected bool
	failure   string
	refused   string // failure class the plugin found in a message
}

func (l *cameraEventListener) newCameraEventDevice(answer cameraEventsDeviceAnswer) *cameraEventDevice {
	device := &cameraEventDevice{
		id:       answer.ID,
		insecure: answer.InsecureSkipVerify,
		locator:  answer.Locator,
		failure:  answer.FailureClass,
	}
	if device.failure != "" {
		return device
	}
	target, err := url.Parse(answer.URL)
	if err != nil || !l.assignment.Permissions.allowsWebSocket(target) {
		device.failure = cameraEventsFailureNotPermitted
		return device
	}
	device.url = target
	return device
}

// allowsWebSocket applies the host and port rules of plugin HTTP requests.
func (p *pluginPermissions) allowsWebSocket(target *url.URL) bool {
	httpURL, ok := webSocketHTTPURL(target)
	if !ok {
		return false
	}
	port, ok := pluginHTTPRequestPort(httpURL)
	return ok && p.allowsHTTPPort(port) && p.allowsHTTPHost(target.Hostname())
}

func (d *cameraEventDevice) condition() (connected bool, failure string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.connected, d.failure
}

func (d *cameraEventDevice) attach(conn *websocket.Conn) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.conn, d.connected, d.failure = conn, true, ""
}

// detach ends the connection and records why.
func (d *cameraEventDevice) detach(failure string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.refused != "" {
		failure = d.refused
	}
	d.conn, d.connected, d.failure = nil, false, failure
}

// settle returns why the connection ended, once the plugin has seen what was
// read from it: what the plugin refused replaces the reason.
func (d *cameraEventDevice) settle() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.refused != "" {
		d.failure, d.refused = d.refused, ""
	}
	return d.failure
}

// refuse ends the connection because of what the device said.
func (d *cameraEventDevice) refuse(failure string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.refused = failure
	if d.conn != nil {
		_ = d.conn.Close()
	}
}

// cameraEventBackoff yields growing delays, and starts over after a connection
// that lasted.
type cameraEventBackoff struct{ last time.Duration }

func (b *cameraEventBackoff) next(failure string, connectedFor time.Duration) time.Duration {
	switch failure {
	case cameraEventsFailureAuthentication, cameraEventsFailureUnsupported:
		return cameraEventsRefusedRetry
	}
	if connectedFor >= cameraEventsRetryMax {
		b.last = 0
	}
	b.last = min(max(2*b.last, cameraEventsRetryBase), cameraEventsRetryMax)
	return b.last
}

// keepConnected connects to a device again and again until the listener stops.
// It shares nothing with other devices that an unreachable one could use up.
func (l *cameraEventListener) keepConnected(device *cameraEventDevice, startWindow time.Duration) {
	if !l.sleep(l.ctx, l.deps.spread(startWindow)) {
		return
	}
	var backoff cameraEventBackoff
	for {
		failure, connectedFor, read := l.connectOnce(device)
		device.detach(failure)
		if read && !l.flush(device) {
			return
		}
		failure = device.settle()
		delay := l.deps.jitter(backoff.next(failure, connectedFor))
		l.manager.logger.Debug().
			Str("assignment_id", l.assignment.AssignmentID).
			Str("device", device.id).
			Str("failure_class", failure).
			Dur("retry_in", delay).
			Msg("Camera event connection ended")
		if !l.sleep(l.ctx, delay) {
			return
		}
	}
}

// connectOnce connects, subscribes and reads until the connection ends. read
// tells whether messages may have been read from the device.
func (l *cameraEventListener) connectOnce(device *cameraEventDevice) (failure string, connectedFor time.Duration, read bool) {
	if !l.manager.reserveCameraEventConnection() {
		return cameraEventsFailureConnectionLimit, 0, false
	}
	defer l.manager.releaseCameraEventConnection()

	// Without a login first: a device that does not answer costs no plugin run,
	// and one that does names the challenge to answer.
	conn, challenge, failure := l.dial(device, nil)
	if failure != "" && challenge == "" {
		return failure, 0, false
	}
	answer, failure := l.askToConnect(device, challenge)
	if failure == "" && conn == nil {
		conn, challenge, failure = l.dial(device, answer.Headers)
	}
	if conn == nil && strings.Contains(strings.ToLower(challenge), "stale=true") {
		// The login was right, but the challenge had expired by then.
		if answer, failure = l.askToConnect(device, challenge); failure == "" {
			conn, _, failure = l.dial(device, answer.Headers)
		}
	}
	if conn == nil {
		return failure, 0, false
	}
	defer func() { _ = conn.Close() }()
	if failure != "" {
		return failure, 0, false
	}
	for _, message := range answer.Messages {
		_ = conn.SetWriteDeadline(time.Now().Add(cameraEventsWriteTimeout))
		if conn.WriteMessage(websocket.TextMessage, []byte(message)) != nil {
			return cameraEventsFailureConnectionLost, 0, false
		}
	}

	device.attach(conn)
	started := time.Now()
	l.read(device, conn)
	return cameraEventsFailureConnectionLost, time.Since(started), true
}

// dial returns a connection, or why there is none. A login challenge comes with
// the authentication class.
func (l *cameraEventListener) dial(device *cameraEventDevice, headers map[string]string) (conn *websocket.Conn, challenge, failure string) {
	dialer := websocket.Dialer{HandshakeTimeout: cameraEventsDialTimeout, NetDialContext: l.deps.netDial}
	if device.url.Scheme == webSocketSecureScheme {
		tlsConfig := l.verifiedTLS
		if device.insecure {
			tlsConfig = l.insecureTLS
		}
		config, err := tlsConfig()
		if err != nil {
			return nil, "", cameraEventsFailureNotPermitted
		}
		dialer.TLSClientConfig = config
	}
	header := http.Header{}
	for key, value := range headers {
		header.Set(key, value)
	}
	ctx, cancel := context.WithTimeout(l.ctx, cameraEventsDialTimeout)
	defer cancel()
	conn, resp, err := dialer.DialContext(ctx, device.url.String(), header)
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
	switch {
	case err == nil:
		return conn, "", ""
	case resp == nil:
		return nil, "", cameraEventsFailureUnreachable
	case resp.StatusCode == http.StatusUnauthorized, resp.StatusCode == http.StatusForbidden:
		return nil, strings.Join(resp.Header.Values("WWW-Authenticate"), ", "), cameraEventsFailureAuthentication
	case resp.StatusCode >= http.StatusInternalServerError:
		return nil, "", cameraEventsFailureUnreachable
	default:
		return nil, "", cameraEventsFailureUnsupported
	}
}

func (l *cameraEventListener) askToConnect(device *cameraEventDevice, challenge string) (cameraEventsDeviceAnswer, string) {
	select {
	case l.connectRuns <- struct{}{}:
		defer func() { <-l.connectRuns }()
	case <-l.ctx.Done():
		return cameraEventsDeviceAnswer{}, cameraEventsFailureConnectionLost
	}
	ctx, cancel := context.WithTimeout(l.ctx, cameraEventsConnectTimeout)
	defer cancel()
	document, err := l.deps.run(ctx, l.assignment, cameraEventsRequest{
		Action: cameraEventsActionConnect,
		Devices: []cameraEventsDeviceInput{{
			ID: device.id, Locator: device.locator, State: device.state, Challenge: challenge,
		}},
	})
	if err != nil || len(document.Devices) != 1 {
		if l.ctx.Err() == nil {
			l.manager.logger.Warn().Err(err).
				Str("assignment_id", l.assignment.AssignmentID).
				Str("device", device.id).
				Msg("Camera event listener could not ask the plugin how to connect")
		}
		return cameraEventsDeviceAnswer{}, cameraEventsFailurePlugin
	}
	answer := document.Devices[0]
	if answer.FailureClass == "" {
		device.state = answer.State
	}
	return answer, answer.FailureClass
}

func (l *cameraEventListener) read(device *cameraEventDevice, conn *websocket.Conn) {
	ended := make(chan struct{})
	defer close(ended)
	go keepCameraEventConnection(l.ctx, conn, ended)

	alive := func() { _ = conn.SetReadDeadline(time.Now().Add(cameraEventsDeadAfter)) }
	conn.SetReadLimit(maxCameraEventBytes)
	conn.SetPongHandler(func(string) error {
		alive()
		return nil
	})
	for {
		// Queuing the last message may have taken longer than the deadline.
		alive()
		_, message, err := conn.ReadMessage()
		if err != nil {
			return
		}
		select {
		case l.queue <- cameraEventItem{device: device, message: string(message)}:
		case <-l.ctx.Done():
			return
		}
	}
}

// keepCameraEventConnection pings the device, so that both ends notice when the
// other is gone, and closes the connection when the listener stops.
func keepCameraEventConnection(ctx context.Context, conn *websocket.Conn, ended <-chan struct{}) {
	ticker := time.NewTicker(cameraEventsPingInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ended:
			return
		case <-ctx.Done():
			_ = conn.Close()
			return
		case <-ticker.C:
			if conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(cameraEventsWriteTimeout)) != nil {
				_ = conn.Close()
				return
			}
		}
	}
}

// flush waits until the plugin has seen every message read from the device, and
// device.state is current again. It is false when the listener stopped.
func (l *cameraEventListener) flush(device *cameraEventDevice) bool {
	flushed := make(chan struct{})
	select {
	case l.queue <- cameraEventItem{device: device, flushed: flushed}:
	case <-l.ctx.Done():
		return false
	}
	select {
	case <-flushed:
		return true
	case <-l.ctx.Done():
		return false
	}
}
