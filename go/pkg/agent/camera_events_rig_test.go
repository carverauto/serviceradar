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
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"math/big"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gorilla/websocket"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

const (
	eventsRigAssignment = "assignment-example"

	// How a device that cannot be reached behaves.
	eventsRigRefuses = "refused"
	eventsRigSilent  = "silent"
)

var errEventsRigUnreachable = errors.New("no route to host")

// eventsRig is a plugin manager whose listeners reach invented WebSocket
// devices over in-memory connections and an invented plugin, inside a synctest
// bubble: every wait runs on the bubble's clock.
//
// The plugin's note about a device is the list of messages it has seen.
type eventsRig struct {
	t       *testing.T
	manager *PluginManager
	started time.Time

	mu      sync.Mutex
	hosts   []string
	devices map[string]*eventsRigDevice
	seen    []string // "<host> <message> after <note>"
	// fail decides the outcome of a run over messages.
	fail func(cameraEventsRequest) (class string, err error)
	// serverTLS makes the devices answer at wss addresses.
	serverTLS *tls.Config
	insecure  bool
}

type eventsRigDevice struct {
	server      *http.Server
	conns       chan net.Conn
	unreachable string // "", eventsRigRefuses or eventsRigSilent
	password    string
	noPong      bool

	attempts []int    // seconds since the start of each dial
	resumed  []string // note given to each connect run
	sockets  []*websocket.Conn
	open     int
}

type eventsRigListener struct{ conns chan net.Conn }

func (l eventsRigListener) Close() error   { return nil }
func (l eventsRigListener) Addr() net.Addr { return &net.TCPAddr{} }
func (l eventsRigListener) Accept() (net.Conn, error) {
	conn, ok := <-l.conns
	if !ok {
		return nil, net.ErrClosed
	}
	return conn, nil
}

func newEventsRig(t *testing.T, dir string, hosts ...string) *eventsRig {
	t.Helper()
	rig := &eventsRig{t: t, started: time.Now(), hosts: hosts, devices: map[string]*eventsRigDevice{}}
	for _, host := range hosts {
		device := &eventsRigDevice{conns: make(chan net.Conn), password: "invented-login"}
		device.server = &http.Server{Handler: rig.handler(device), ReadHeaderTimeout: time.Minute}
		rig.devices[host] = device
		go func() { _ = device.server.Serve(eventsRigListener{device.conns}) }()
	}
	rig.manager = NewPluginManager(t.Context(), PluginManagerConfig{
		Logger: logger.NewTestLogger(), CacheDir: dir, LocalStoreDir: dir,
	})
	rig.manager.cameraEvents.deps = cameraEventDeps{
		run:     rig.run,
		netDial: rig.dial,
		jitter:  func(d time.Duration) time.Duration { return d },
		spread:  func(d time.Duration) time.Duration { return d },
	}
	t.Cleanup(func() {
		rig.manager.Stop()
		for _, device := range rig.devices {
			close(device.conns)
			_ = device.server.Close()
		}
	})
	return rig
}

func (r *eventsRig) handler(device *eventsRigDevice) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		password := device.password
		r.mu.Unlock()
		if req.Header.Get("Authorization") != password {
			w.Header().Set("WWW-Authenticate", "invented-challenge")
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		upgrader := websocket.Upgrader{}
		conn, err := upgrader.Upgrade(w, req, nil)
		if err != nil {
			return
		}
		_, subscription, err := conn.ReadMessage()
		if err != nil || string(subscription) != "subscribe" {
			_ = conn.Close()
			return
		}
		r.mu.Lock()
		device.sockets = append(device.sockets, conn)
		device.open++
		noPong := device.noPong
		r.mu.Unlock()
		if noPong {
			conn.SetPingHandler(func(string) error { return nil })
		}
		_, _, _ = conn.ReadMessage() // answers pings until the connection ends
		r.mu.Lock()
		device.open--
		r.mu.Unlock()
		_ = conn.Close()
	})
}

func (r *eventsRig) dial(ctx context.Context, _, addr string) (net.Conn, error) {
	host, _, _ := net.SplitHostPort(addr)
	r.mu.Lock()
	device := r.devices[host]
	device.attempts = append(device.attempts, int(time.Since(r.started).Seconds()))
	unreachable := device.unreachable
	serverTLS := r.serverTLS
	r.mu.Unlock()
	switch unreachable {
	case eventsRigRefuses:
		return nil, errEventsRigUnreachable
	case eventsRigSilent:
		<-ctx.Done()
		return nil, ctx.Err()
	}
	near, far := net.Pipe()
	if serverTLS != nil {
		far = tls.Server(far, serverTLS)
	}
	device.conns <- far
	return near, nil
}

func (r *eventsRig) run(_ context.Context, _ *pluginAssignment, request cameraEventsRequest) (cameraEventsDocument, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var document cameraEventsDocument
	switch request.Action {
	case cameraEventsActionPlan:
		// One device a page.
		if request.Offset < len(r.hosts) {
			host := r.hosts[request.Offset]
			scheme := "ws"
			if r.serverTLS != nil {
				scheme = webSocketSecureScheme
			}
			document.Devices = []cameraEventsDeviceAnswer{{
				ID: host, URL: scheme + "://" + host + "/events", InsecureSkipVerify: r.insecure,
			}}
			document.NextOffset = request.Offset + 1
		}
	case cameraEventsActionConnect:
		input := request.Devices[0]
		r.devices[input.ID].resumed = append(r.devices[input.ID].resumed, input.State)
		require.Equal(r.t, "invented-challenge", input.Challenge)
		document.Devices = []cameraEventsDeviceAnswer{{
			ID: input.ID, Headers: map[string]string{"Authorization": "invented-login"},
			Messages: []string{"subscribe"}, State: input.State,
		}}
	case cameraEventsActionEvents:
		class := ""
		if r.fail != nil {
			var err error
			if class, err = r.fail(request); err != nil {
				return cameraEventsDocument{}, err
			}
		}
		for _, input := range request.Devices {
			answer := cameraEventsDeviceAnswer{ID: input.ID, FailureClass: class, State: input.State}
			if class != cameraEventsFailureEmit {
				for _, message := range input.Messages {
					r.seen = append(r.seen, input.ID+" "+message+" after "+strconv.Quote(answer.State))
					answer.State = strings.TrimSpace(answer.State + " " + message)
				}
			}
			document.Devices = append(document.Devices, answer)
		}
	}
	return document, nil
}

// assign admits one assignment with this config generation; "" removes it.
func (r *eventsRig) assign(generation string) {
	var admitted []*pluginAssignment
	if generation != "" {
		assignment := &pluginAssignment{
			AssignmentID: eventsRigAssignment,
			generation:   generation,
			ParamsJSON:   []byte(`{"event_mode":"listen_websocket"}`),
			Capabilities: map[string]bool{"websocket_connect": true, pluginCapabilityEmitTelemetry: true},
			Permissions:  pluginPermissions{AllowedNetworks: []string{"192.0.2.0/24"}, AllowedPorts: []int{80, 443}},
		}
		assignment.Permissions.normalize()
		admitted = append(admitted, assignment)
	}
	r.manager.syncCameraEventListeners(admitted)
	r.sleep(time.Second)
}

func (r *eventsRig) sleep(d time.Duration) {
	time.Sleep(d)
	synctest.Wait()
}

func (r *eventsRig) edit(change func()) {
	r.mu.Lock()
	defer r.mu.Unlock()
	change()
}

// say sends messages over the latest connection of eventsCamA.
func (r *eventsRig) say(messages ...string) {
	r.t.Helper()
	r.mu.Lock()
	sockets := r.devices[eventsCamA].sockets
	r.mu.Unlock()
	for _, message := range messages {
		require.NoError(r.t, sockets[len(sockets)-1].WriteMessage(websocket.TextMessage, []byte(message)))
	}
	r.sleep(time.Second)
}

// drop closes the latest connection of eventsCamA.
func (r *eventsRig) drop() {
	r.mu.Lock()
	sockets := r.devices[eventsCamA].sockets
	r.mu.Unlock()
	_ = sockets[len(sockets)-1].UnderlyingConn().Close()
	synctest.Wait()
}

func (r *eventsRig) tookEvents() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	seen := slices.Clone(r.seen)
	r.seen = nil
	return seen
}

func (r *eventsRig) tookAttempts(host string) []int {
	r.mu.Lock()
	defer r.mu.Unlock()
	attempts := r.devices[host].attempts
	r.devices[host].attempts = nil
	return attempts
}

func (r *eventsRig) openSockets(host string) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.devices[host].open
}

// disconnected maps the devices without a connection to why.
func (r *eventsRig) disconnected() map[string]string {
	classes := map[string]string{}
	for _, device := range r.manager.cameraEvents.listener(eventsRigAssignment).status().Devices {
		classes[device.ID] = device.FailureClass
	}
	return classes
}

func (r *eventsRig) engineConnections() int {
	return r.manager.Snapshot().OpenConnections
}

// eventsRigCertificates invents a certificate authority and a certificate it
// signed for the device at host, valid on the bubble's clock.
func eventsRigCertificates(t *testing.T, host string) (server *tls.Config, roots *x509.CertPool) {
	t.Helper()
	now := time.Now()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	ca := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Invented Camera CA"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	require.NoError(t, err)
	caCert, err := x509.ParseCertificate(caDER)
	require.NoError(t, err)

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: host},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour),
		IPAddresses: []net.IP{net.ParseIP(host)},
		KeyUsage:    x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, caCert, &key.PublicKey, caKey)
	require.NoError(t, err)

	roots = x509.NewCertPool()
	roots.AddCert(caCert)
	return &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{{Certificate: [][]byte{leafDER}, PrivateKey: key}},
	}, roots
}
