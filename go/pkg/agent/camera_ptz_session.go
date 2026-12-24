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
	"strings"
	"sync"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

const (
	maxCameraPTZSessions = 4

	// cameraPTZLease is how long a camera moves without a confirmation.
	cameraPTZLease = time.Second

	cameraPTZRunTimeout = 2 * time.Second
	// A run without a locator first finds the camera in its assignment.
	cameraPTZLocateTimeout = 10 * time.Second

	cameraPTZStopRetry       = 500 * time.Millisecond
	cameraPTZSlowStopRetry   = 5 * time.Second
	cameraPTZFastRetryPeriod = 30 * time.Second

	// Time for a run in flight and the stop after it, inside the agent's own
	// shutdown limit.
	cameraPTZShutdownWait = 5 * time.Second
)

// Reasons a stopped event gives. They are a wire contract with core.
const (
	cameraPTZStopReleased   = "released"
	cameraPTZStopDeadMan    = "dead_man"
	cameraPTZStopClosed     = "closed"
	cameraPTZStopSuperseded = "superseded"
	cameraPTZStopStreamLost = "stream_lost"
	cameraPTZStopShutdown   = "shutdown"
)

const (
	cameraPTZFailureTooManySessions = "too_many_sessions"
	cameraPTZFailureSessionUnknown  = "session_unknown"
)

// cameraPTZRunner sends one request to a camera through its plugin.
type cameraPTZRunner func(ctx context.Context, assignmentID string, request cameraPTZRequest) cameraPTZDocument

// cameraPTZManager holds the camera control sessions of this agent. It sends
// each camera one request at a time, the owed stop before anything else, and
// stops a camera by itself when nobody confirms its movement.
type cameraPTZManager struct {
	run cameraPTZRunner
	// release tells the runner that no camera of an assignment is controlled or
	// prepared any more.
	release func(assignmentID string)
	// revision identifies what an assignment runs now; empty without one.
	revision func(assignmentID string) string
	markers  cameraPTZMarkers
	logger   logger.Logger

	mu sync.Mutex
	// emit queues an event on the current control stream; nil without one. It
	// must not block: a stalled stream may not delay a stop.
	emit    func(*proto.CameraPtzEvent)
	cameras map[cameraPTZKey]*ptzCamera
	// prepared holds the cameras that open pages asked to prepare; reads counts
	// the plugin runs in flight for them.
	prepared map[cameraPTZKey]*ptzPrepared
	reads    int
	// drained is set once the agent shuts down, and closed when no camera is
	// left to stop.
	drained   chan struct{}
	abandoned bool
}

type ptzSession struct {
	id  string
	seq uint64
}

// ptzCommand is an open, move or preset that waits for its turn.
type ptzCommand struct {
	request  cameraPTZRequest
	session  *ptzSession
	seq      uint64
	received time.Time
}

// ptzStop is a stop the camera has not accepted yet. session is nil when nobody
// is waiting to hear about it.
type ptzStop struct {
	session  *ptzSession
	seq      uint64
	reason   string
	received time.Time
	reported bool
}

// ptzCamera is one camera with a session or an owed stop.
type ptzCamera struct {
	key     cameraPTZKey
	session *ptzSession
	locator string

	// kept is what a session opened with instead of asking the camera. While
	// unproven, the camera has not accepted a command sent with it yet. relocate:
	// it was wrong, so the camera is looked up again before the next command.
	kept     *ptzCameraState
	unproven bool
	relocate bool

	running bool
	stop    *ptzStop
	open    *ptzCommand
	next    *ptzCommand

	// moving: a continuous move was sent and no stop accepted since. The marker
	// file exists for as long. travelling: a preset was sent, which ends by
	// itself, so only an operator's own stop interrupts it.
	moving     bool
	travelling bool

	holdID     string
	deadHoldID string
	leaseEnds  time.Time
	lease      *time.Timer

	retry        *time.Timer
	failingSince time.Time
}

func newCameraPTZManager(
	run cameraPTZRunner,
	release func(string),
	revision func(string) string,
	markerDir string,
	log logger.Logger,
) *cameraPTZManager {
	return &cameraPTZManager{
		run:      run,
		release:  release,
		revision: revision,
		markers:  cameraPTZMarkers{dir: markerDir},
		logger:   log,
		cameras:  make(map[cameraPTZKey]*ptzCamera),
		prepared: make(map[cameraPTZKey]*ptzPrepared),
	}
}

// Recover stops the cameras an earlier agent process left moving. A session
// opened on one of them waits for that stop.
func (m *cameraPTZManager) Recover() {
	keys, err := m.markers.load()
	if err != nil {
		m.logger.Warn().Err(err).Msg("Failed to read camera PTZ markers")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, key := range keys {
		c := &ptzCamera{key: key, moving: true}
		m.cameras[key] = c
		c.requestStop(nil, cameraPTZStopShutdown)
		m.pump(c)
	}
}

// StreamOpened directs events to a new control stream.
func (m *cameraPTZManager) StreamOpened(emit func(*proto.CameraPtzEvent)) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.emit = emit
}

// StreamLost stops every camera, because nobody can confirm a movement now.
func (m *cameraPTZManager) StreamLost() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.endAll(cameraPTZStopStreamLost)
	m.emit = nil
}

// Shutdown stops every camera and waits a bounded time for the cameras to
// accept it. The marker of one that did not stays for the next start.
func (m *cameraPTZManager) Shutdown() {
	m.mu.Lock()
	drained := make(chan struct{})
	m.drained = drained
	for key, slot := range m.prepared {
		slot.expiry.Stop()
		delete(m.prepared, key)
	}
	for _, c := range m.cameras {
		c.cancelRetry()
	}
	m.endAll(cameraPTZStopShutdown)
	if len(m.cameras) == 0 {
		m.mu.Unlock()
		return
	}
	m.mu.Unlock()

	deadline := time.NewTimer(cameraPTZShutdownWait)
	defer deadline.Stop()
	select {
	case <-drained:
	case <-deadline.C:
		m.mu.Lock()
		defer m.mu.Unlock()
		m.abandoned = true
		for _, c := range m.cameras {
			c.cancelRetry()
		}
		m.logger.Warn().Int("cameras", len(m.cameras)).Msg("Cameras may still be moving after agent shutdown")
	}
}

func (m *cameraPTZManager) endAll(reason string) {
	for _, c := range m.cameras {
		if c.session != nil {
			c.end(reason)
		}
		m.pump(c)
	}
}

// Handle takes one frame from core.
func (m *cameraPTZManager) Handle(frame *proto.CameraPtzRequest) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.drained != nil {
		return
	}

	session := &ptzSession{id: frame.GetSessionId(), seq: frame.GetSeq()}
	if open := frame.GetOpen(); open != nil {
		m.open(session, newCameraPTZKey(open))
		return
	}
	if prepare := frame.GetPrepare(); prepare != nil {
		m.prepare(session, newCameraPTZKey(prepare))
		return
	}

	c := m.cameraOf(session.id)
	if c == nil {
		m.fail(session, session.seq, cameraPTZFailureSessionUnknown)
		return
	}
	c.session.seq = frame.GetSeq()
	switch action := frame.GetAction().(type) {
	case *proto.CameraPtzRequest_Move:
		m.move(c, action.Move)
	case *proto.CameraPtzRequest_Hold:
		if c.holdID != "" && action.Hold.GetHoldId() == c.holdID {
			m.renewLease(c)
		}
	case *proto.CameraPtzRequest_Stop:
		c.requestStop(c.session, cameraPTZStopReleased)
	case *proto.CameraPtzRequest_Preset:
		if c.holdID != "" {
			c.requestStop(c.session, cameraPTZStopReleased)
		}
		c.next = c.command(cameraPTZRequest{Action: cameraPTZActionPreset, PresetID: action.Preset.GetPresetId()})
	case *proto.CameraPtzRequest_Close:
		c.end(cameraPTZStopClosed)
	}
	m.pump(c)
}

func newCameraPTZKey(open *proto.CameraPtzOpen) cameraPTZKey {
	return cameraPTZKey{
		AssignmentID:   strings.TrimSpace(open.GetPluginAssignmentId()),
		VendorCameraID: strings.TrimSpace(open.GetVendorCameraId()),
	}
}

func (m *cameraPTZManager) cameraOf(sessionID string) *ptzCamera {
	for _, c := range m.cameras {
		if c.session != nil && c.session.id == sessionID {
			return c
		}
	}
	return nil
}

func (m *cameraPTZManager) open(session *ptzSession, key cameraPTZKey) {
	if key.AssignmentID == "" || key.VendorCameraID == "" {
		m.fail(session, session.seq, cameraPTZFailureAssignmentNotFound)
		return
	}
	others := 0
	for otherKey, other := range m.cameras {
		if other.session != nil && otherKey != key {
			others++
		}
	}
	if others >= maxCameraPTZSessions {
		m.fail(session, session.seq, cameraPTZFailureTooManySessions)
		return
	}

	c := m.cameras[key]
	if c == nil {
		c = &ptzCamera{key: key}
		m.cameras[key] = c
	}
	// The new session waits for the stop; whoever had the camera is told now.
	if owed := c.stop; owed != nil && !owed.reported {
		m.stopped(owed.session, owed.seq, owed.reason, !c.moving)
	}
	if old := c.session; old != nil {
		m.stopped(old, old.seq, cameraPTZStopSuperseded, !c.moving)
	}
	c.travelling = false
	c.requestStop(nil, cameraPTZStopSuperseded)
	c.session = session
	c.open = c.command(cameraPTZRequest{Action: cameraPTZActionOpen})
	m.pump(c)
}

func (m *cameraPTZManager) move(c *ptzCamera, move *proto.CameraPtzMove) {
	holdID := move.GetHoldId()
	if holdID == "" || holdID == c.deadHoldID {
		return
	}
	c.holdID = holdID
	c.next = c.command(cameraPTZRequest{
		Action: cameraPTZActionMove, Pan: move.GetPan(), Tilt: move.GetTilt(), Zoom: move.GetZoom(),
	})
	m.renewLease(c)
}

func (m *cameraPTZManager) renewLease(c *ptzCamera) {
	c.leaseEnds = time.Now().Add(cameraPTZLease)
	if c.lease != nil {
		c.lease.Reset(cameraPTZLease)
		return
	}
	c.lease = time.AfterFunc(cameraPTZLease, func() {
		m.mu.Lock()
		defer m.mu.Unlock()
		if c.holdID == "" || time.Now().Before(c.leaseEnds) {
			return
		}
		c.requestStop(c.session, cameraPTZStopDeadMan)
		m.pump(c)
	})
}

func (c *ptzCamera) command(request cameraPTZRequest) *ptzCommand {
	return &ptzCommand{request: request, session: c.session, seq: c.session.seq, received: time.Now()}
}

// dropHold ends the current press. Its id is dead: whatever the network still
// delivers for it cannot move the camera again.
func (c *ptzCamera) dropHold() {
	if c.holdID == "" {
		return
	}
	c.holdID, c.deadHoldID = "", c.holdID
	c.lease.Stop()
}

// requestStop replaces whatever waits for the camera, and a pending retry.
func (c *ptzCamera) requestStop(session *ptzSession, reason string) {
	c.next = nil
	c.dropHold()
	c.stop = &ptzStop{session: session, reason: reason, received: time.Now()}
	if session != nil {
		c.stop.seq = session.seq
	}
	c.cancelRetry()
}

func (c *ptzCamera) cancelRetry() {
	if c.retry != nil {
		c.retry.Stop()
		c.retry = nil
	}
}

func (c *ptzCamera) end(reason string) {
	session := c.session
	c.session, c.open = nil, nil
	c.travelling = false
	c.requestStop(session, reason)
}
