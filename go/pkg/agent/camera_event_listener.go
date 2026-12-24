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
	"crypto/tls"
	"errors"
	"math/rand/v2"
	"net"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/tlsclient"
)

const (
	// maxCameraEventListeners bounds the connections of one agent when its plugin
	// engine has no limit of its own; with a limit, the limit alone does. One
	// costs two goroutines, its socket and TLS buffers and the plugin's note
	// about the device: tens of kilobytes.
	maxCameraEventListeners = 2048

	// Each connect run has a plugin instance, and may ask its device something.
	cameraEventsConnectRuns    = 4
	cameraEventsPlanTimeout    = 30 * time.Second
	cameraEventsConnectTimeout = 20 * time.Second

	// Queued messages get this long once a listener has to stop.
	cameraEventsDrainTimeout = 5 * time.Second

	// First connections of an assignment are spread out over this much per
	// device, and over no more than the time of maxCameraEventListeners.
	cameraEventsStartSpread = 10 * time.Millisecond
)

// cameraEventListeners are the running listeners by assignment. The zero value
// is ready to use.
type cameraEventListeners struct {
	mu      sync.Mutex
	byID    map[string]*cameraEventListener
	open    int
	running sync.WaitGroup
	// deps replaces what a listener reaches the outside through, in tests.
	deps cameraEventDeps
}

type cameraEventDeps struct {
	run     func(context.Context, *pluginAssignment, cameraEventsRequest) (cameraEventsDocument, error)
	netDial func(ctx context.Context, network, addr string) (net.Conn, error)
	// jitter varies a delay, so that devices lost together do not return together.
	jitter func(time.Duration) time.Duration
	// spread draws a delay evenly from zero to the given one.
	spread func(time.Duration) time.Duration
}

func (c *cameraEventListeners) listener(assignmentID string) *cameraEventListener {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.byID[assignmentID]
}

// syncCameraEventListeners starts, keeps and stops listeners so that they match
// the admitted assignments. An assignment that did not change keeps its
// connections.
func (m *PluginManager) syncCameraEventListeners(admitted []*pluginAssignment) {
	c := &m.cameraEvents
	c.mu.Lock()
	defer c.mu.Unlock()

	next := make(map[string]*cameraEventListener)
	for _, assignment := range admitted {
		if assignment.isStreaming() || !assignment.listensForCameraEvents() {
			continue
		}
		previous := c.byID[assignment.AssignmentID]
		if previous != nil && previous.assignment.generation == assignment.generation {
			next[assignment.AssignmentID] = previous
			continue
		}
		listener := m.newCameraEventListener(assignment)
		next[assignment.AssignmentID] = listener
		if previous != nil {
			previous.stop()
		}
		c.running.Go(func() { listener.serve(previous) })
	}
	for id, previous := range c.byID {
		if next[id] == nil {
			previous.stop()
			c.running.Go(func() {
				<-previous.done
				// Not when it was assigned again in the meantime.
				if c.listener(id) == nil {
					m.cameraEventModules.release(id)
				}
			})
		}
	}
	c.byID = next
}

// stopCameraEventListeners ends all listeners and waits for them.
func (m *PluginManager) stopCameraEventListeners() {
	m.syncCameraEventListeners(nil)
	m.cameraEvents.running.Wait()
}

// cameraEventListener keeps one connection to each device of an assignment.
type cameraEventListener struct {
	manager     *PluginManager
	assignment  *pluginAssignment
	deps        cameraEventDeps
	verifiedTLS func() (*tls.Config, error)
	insecureTLS func() (*tls.Config, error)

	ctx  context.Context
	stop context.CancelFunc
	done chan struct{}

	queue       chan cameraEventItem
	connectRuns chan struct{}

	// inherited is what the plugin remembered in the listener this one replaces.
	inherited map[string]string

	mu      sync.Mutex
	planned bool
	failure string
	devices []*cameraEventDevice
}

func (m *PluginManager) newCameraEventListener(assignment *pluginAssignment) *cameraEventListener {
	listener := &cameraEventListener{
		manager:     m,
		assignment:  assignment,
		deps:        m.cameraEvents.deps,
		done:        make(chan struct{}),
		queue:       make(chan cameraEventItem, maxCameraEventsBatchMessages),
		connectRuns: make(chan struct{}, cameraEventsConnectRuns),
	}
	listener.ctx, listener.stop = context.WithCancel(m.ctx)
	if listener.deps.run == nil {
		listener.deps.run = m.runCameraEvents
	}
	if listener.deps.jitter == nil {
		listener.deps.jitter = func(d time.Duration) time.Duration {
			return d*3/4 + rand.N(d/2+1)
		}
	}
	if listener.deps.spread == nil {
		listener.deps.spread = func(d time.Duration) time.Duration { return rand.N(d + 1) }
	}
	// One TLS config each, so that skipping verification is logged once and not
	// for every attempt.
	exec := &pluginExecution{manager: m, assignment: assignment}
	tlsConfig := func(insecure bool) func() (*tls.Config, error) {
		return sync.OnceValues(func() (*tls.Config, error) {
			return exec.pluginTLSConfig(tlsclient.Policy{
				InsecureSkipVerify: insecure,
				OptIn:              "camera_events.insecure_skip_verify",
				Target:             assignment.AssignmentID,
			})
		})
	}
	listener.verifiedTLS, listener.insecureTLS = tlsConfig(false), tlsConfig(true)
	return listener
}

// serve runs until the listener is stopped. It first waits for the one it
// replaces and takes over what the plugin remembered about each device, so that
// a config change does not repeat events.
func (l *cameraEventListener) serve(previous *cameraEventListener) {
	defer close(l.done)
	defer l.stop()

	if previous != nil {
		<-previous.done
		l.inherited = previous.remembered()
	}
	devices, ok := l.plan()
	if !ok {
		return
	}

	work, abandon := context.WithCancel(context.WithoutCancel(l.ctx))
	defer abandon()
	dispatched := make(chan struct{})
	go func() {
		defer close(dispatched)
		l.dispatch(work)
	}()

	startWindow := time.Duration(min(len(devices), maxCameraEventListeners)) * cameraEventsStartSpread
	var connections sync.WaitGroup
	for _, device := range devices {
		if device.url == nil {
			continue
		}
		connections.Go(func() { l.keepConnected(device, startWindow) })
	}
	connections.Wait()
	close(l.queue)
	select {
	case <-dispatched:
	case <-time.After(cameraEventsDrainTimeout):
		abandon()
		<-dispatched
	}
}

// remembered may be called once the listener is done.
func (l *cameraEventListener) remembered() map[string]string {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.planned {
		return l.inherited
	}
	states := make(map[string]string, len(l.devices))
	for _, device := range l.devices {
		states[device.id] = device.state
	}
	return states
}

// plan asks the plugin for the devices until it answers. ok is false when the
// listener was stopped first or the plugin cannot do this.
func (l *cameraEventListener) plan() ([]*cameraEventDevice, bool) {
	backoff := cameraEventBackoff{}
	for l.ctx.Err() == nil {
		devices, err := l.planOnce()
		if err == nil {
			l.mu.Lock()
			l.planned, l.failure, l.devices = true, "", devices
			l.mu.Unlock()
			return devices, true
		}
		if l.ctx.Err() != nil {
			return nil, false
		}

		upgrade := errors.Is(err, errEntrypointNotFound)
		l.mu.Lock()
		l.failure = cameraEventsFailurePlugin
		if upgrade {
			l.failure = cameraEventsFailurePluginUpgrade
		}
		l.mu.Unlock()
		l.manager.logger.Warn().Err(err).
			Str("assignment_id", l.assignment.AssignmentID).
			Bool("plugin_upgrade_required", upgrade).
			Msg("Camera event listener could not ask the plugin for its devices")
		if upgrade || !l.sleep(l.ctx, l.deps.jitter(backoff.next("", 0))) {
			return nil, false
		}
	}
	return nil, false
}

func (l *cameraEventListener) planOnce() ([]*cameraEventDevice, error) {
	var devices []*cameraEventDevice
	seen := map[string]bool{}
	for offset := 0; ; {
		ctx, cancel := context.WithTimeout(l.ctx, cameraEventsPlanTimeout)
		document, err := l.deps.run(ctx, l.assignment, cameraEventsRequest{Action: cameraEventsActionPlan, Offset: offset})
		cancel()
		if err != nil {
			return nil, err
		}
		if document.FailureClass != "" {
			return nil, errCameraEventsInvalidDocument
		}
		for _, answer := range document.Devices {
			if answer.ID == "" || seen[answer.ID] {
				continue
			}
			seen[answer.ID] = true
			device := l.newCameraEventDevice(answer)
			device.state = l.inherited[answer.ID]
			devices = append(devices, device)
		}
		if document.NextOffset <= offset {
			return devices, nil
		}
		offset = document.NextOffset
	}
}

func (l *cameraEventListener) status() cameraEventsStatus {
	l.mu.Lock()
	defer l.mu.Unlock()
	status := cameraEventsStatus{
		Schema:       cameraEventsStatusSchema,
		FailureClass: l.failure,
		Planned:      l.planned,
		Total:        len(l.devices),
	}
	for _, device := range l.devices {
		connected, failure := device.condition()
		switch {
		case connected:
			status.Connected++
		case len(status.Devices) < maxCameraEventsStatusDevices:
			status.Devices = append(status.Devices, cameraEventsDeviceStatus{ID: device.id, FailureClass: failure})
		default:
			status.Omitted++
		}
	}
	return status
}

// reserveCameraEventConnection counts a listener's connection against the
// engine's limit. It leaves free what the admitted assignments asked for, so
// that listening never keeps a check from connecting. Only without a limit are
// listeners bounded by maxCameraEventListeners.
func (m *PluginManager) reserveCameraEventConnection() bool {
	m.statsMu.Lock()
	requested := m.stats.requestedConnections
	m.statsMu.Unlock()
	m.limitsMu.Lock()
	limit := m.limits.MaxOpenConnections
	m.limitsMu.Unlock()

	allowed := maxCameraEventListeners
	if limit > 0 {
		allowed = limit - requested
	}
	m.cameraEvents.mu.Lock()
	defer m.cameraEvents.mu.Unlock()
	if m.cameraEvents.open >= allowed || !m.reserveConnection() {
		return false
	}
	m.cameraEvents.open++
	return true
}

func (m *PluginManager) releaseCameraEventConnection() {
	m.cameraEvents.mu.Lock()
	m.cameraEvents.open--
	m.cameraEvents.mu.Unlock()
	m.releaseConnection()
}

func (l *cameraEventListener) sleep(ctx context.Context, d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}
