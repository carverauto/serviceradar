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
	"time"

	"github.com/carverauto/serviceradar/proto"
)

// pump sends the camera its next request, or forgets a camera that has nothing
// left to do. The caller holds the manager's lock.
func (m *cameraPTZManager) pump(c *ptzCamera) {
	if c.stop != nil && !c.moving && !c.travelling {
		m.stopped(c.stop.session, c.stop.seq, c.stop.reason, true)
		c.stop = nil
		c.failingSince = time.Time{}
	}

	switch {
	case c.running, c.retry != nil, m.abandoned:
	case c.stop != nil:
		m.start(c, cameraPTZRequest{Action: cameraPTZActionStop}, c.stop.received, func(document cameraPTZDocument) {
			m.finishStop(c, document.FailureClass)
		})
	case c.open != nil:
		if m.openPrepared(c) {
			return
		}
		command := c.open
		c.open = nil
		m.start(c, command.request, command.received, func(document cameraPTZDocument) {
			m.finishOpen(c, command, document)
		})
	case c.next != nil && c.relocate:
		m.start(c, cameraPTZRequest{Action: cameraPTZActionOpen}, c.next.received, func(document cameraPTZDocument) {
			m.finishRelocate(c, document)
		})
	case c.next != nil:
		command, wasMoving := c.next, c.moving
		c.next = nil
		c.moving = c.moving || command.request.Action == cameraPTZActionMove
		c.travelling = command.request.Action == cameraPTZActionPreset
		m.start(c, command.request, command.received, func(document cameraPTZDocument) {
			m.finishCommand(c, command, wasMoving, document.FailureClass)
		})
	case c.session == nil && m.cameras[c.key] == c:
		m.forget(c.key)
		if m.drained != nil && len(m.cameras) == 0 {
			close(m.drained)
		}
	}
}

func (m *cameraPTZManager) forget(key cameraPTZKey) {
	delete(m.cameras, key)
	m.releaseUnused(key.AssignmentID)
}

func (m *cameraPTZManager) releaseUnused(assignmentID string) {
	for key := range m.cameras {
		if key.AssignmentID == assignmentID {
			return
		}
	}
	for key := range m.prepared {
		if key.AssignmentID == assignmentID {
			return
		}
	}
	// Not under the lock, which a stop needs. A run that this overtakes sets up
	// again what it needs.
	go m.release(assignmentID)
}

// start runs one request and hands its answer to finish under the lock.
func (m *cameraPTZManager) start(c *ptzCamera, request cameraPTZRequest, received time.Time, finish func(cameraPTZDocument)) {
	request.VendorCameraID, request.Locator = c.key.VendorCameraID, c.locator
	if request.Action == cameraPTZActionOpen {
		request.Locator = ""
	}
	retrying := !c.failingSince.IsZero()
	c.running = true
	go func() {
		document := m.execute(c.key, request)
		m.logRun(c.key, request.Action, document.FailureClass, time.Since(received), retrying)

		m.mu.Lock()
		defer m.mu.Unlock()
		c.running = false
		if request.Action != cameraPTZActionOpen && document.FailureClass == "" {
			c.accepted(document.Locator)
		}
		finish(document)
		m.pump(c)
	}()
}

// execute keeps the marker file in step with what the camera may be doing: it
// exists before the first move is sent and until a stop is accepted.
func (m *cameraPTZManager) execute(key cameraPTZKey, request cameraPTZRequest) cameraPTZDocument {
	if request.Action == cameraPTZActionMove {
		if err := m.markers.add(key); err != nil {
			m.logger.Error().Err(err).Msg("Refused a camera movement: its marker file could not be written")
			return cameraPTZDocument{FailureClass: cameraPTZFailureUnsupported}
		}
	}

	timeout := cameraPTZRunTimeout
	if request.Locator == "" {
		timeout = cameraPTZLocateTimeout
	}
	// Not tied to the control stream or the push loop: a stop has to outlive both.
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	document := m.run(ctx, key.AssignmentID, request)

	if request.Action == cameraPTZActionStop && document.FailureClass == "" {
		m.unmark(key)
	}
	return document
}

func (m *cameraPTZManager) unmark(key cameraPTZKey) {
	if err := m.markers.remove(key); err != nil {
		m.logger.Warn().Err(err).Msg("Failed to remove a camera PTZ marker; the camera is stopped again at the next start")
	}
}

// logRun records frame_to_response_ms, from the frame's arrival to the camera's
// answer, for every request: the agent's share of the control delay.
func (m *cameraPTZManager) logRun(key cameraPTZKey, action, failureClass string, elapsed time.Duration, retrying bool) {
	event := m.logger.Info()
	if retrying {
		event = m.logger.Debug()
	}
	event.
		Str("assignment_id", key.AssignmentID).
		Str("action", action).
		Str("failure_class", failureClass).
		Int64("frame_to_response_ms", elapsed.Milliseconds()).
		Msg("Camera PTZ request")
}

func (m *cameraPTZManager) finishOpen(c *ptzCamera, command *ptzCommand, document cameraPTZDocument) {
	if c.session != command.session {
		return
	}
	if document.FailureClass != "" {
		m.failOpen(c, command.seq, document.FailureClass)
		return
	}
	c.locator = document.Locator
	c.kept, c.unproven, c.relocate = nil, false, false
	m.send(command.session, command.seq, &proto.CameraPtzEvent{Event: &proto.CameraPtzEvent_Opened{
		Opened: document.opened(),
	}})
}

func (d cameraPTZDocument) opened() *proto.CameraPtzOpened {
	presets := make([]*proto.CameraPtzPreset, 0, len(d.Presets))
	for _, preset := range d.Presets {
		presets = append(presets, &proto.CameraPtzPreset{Id: preset.ID, Name: preset.Name})
	}
	return &proto.CameraPtzOpened{Presets: presets, CapabilitiesJson: string(d.Capabilities)}
}

// failOpen ends a session that never opened.
func (m *cameraPTZManager) failOpen(c *ptzCamera, seq uint64, failureClass string) {
	m.fail(c.session, seq, failureClass)
	c.session, c.open, c.next = nil, nil, nil
	c.dropHold()
}

func (m *cameraPTZManager) finishCommand(c *ptzCamera, command *ptzCommand, wasMoving bool, failureClass string) {
	retry := m.keptWasWrong(c, command, failureClass)
	if cameraPTZRefused(failureClass) {
		c.travelling = false
		if c.moving && !wasMoving {
			c.moving = false
			m.unmark(c.key)
		}
		if !c.moving && c.next == nil {
			c.dropHold()
		}
	}
	switch {
	case c.session != command.session, retry:
	case failureClass != "":
		m.fail(command.session, command.seq, failureClass)
	default:
		m.send(command.session, command.seq, &proto.CameraPtzEvent{Event: &proto.CameraPtzEvent_Applied{
			Applied: &proto.CameraPtzApplied{},
		}})
	}
}

// cameraPTZRefused reports a failure that proves the camera did not act on the
// request. After any other failure it may have.
func cameraPTZRefused(failureClass string) bool {
	switch failureClass {
	case cameraPTZFailureAuthentication,
		cameraPTZFailureNotPermitted,
		cameraPTZFailureControlQueue,
		cameraPTZFailurePresetNotFound,
		cameraPTZFailureUnsupported,
		cameraPTZFailureAssignmentNotFound,
		cameraPTZFailurePluginUpgrade:
		return true
	default:
		return false
	}
}

func (m *cameraPTZManager) finishStop(c *ptzCamera, failureClass string) {
	if failureClass == "" {
		c.moving, c.travelling = false, false
		return
	}
	if c.stop == nil {
		return
	}
	if !c.stop.reported {
		c.stop.reported = true
		m.stopped(c.stop.session, c.stop.seq, c.stop.reason, false)
	}
	if c.open != nil {
		m.failOpen(c, c.open.seq, failureClass)
	}

	if c.unproven || c.relocate || failureClass == cameraPTZFailureAssignmentNotFound {
		// Whatever was known about the camera is wrong: look it up for the retry.
		m.dropKept(c)
		c.locator, c.unproven, c.relocate = "", false, true
	}

	// The plugin has no stop for this camera, so asking again changes nothing.
	if failureClass == cameraPTZFailureUnsupported {
		c.stop, c.failingSince = nil, time.Time{}
		return
	}
	if m.abandoned {
		return
	}

	if c.failingSince.IsZero() {
		c.failingSince = time.Now()
	}
	delay := cameraPTZStopRetry
	if time.Since(c.failingSince) >= cameraPTZFastRetryPeriod {
		delay = cameraPTZSlowStopRetry
		// The camera may have moved to another address: look it up again.
		c.locator = ""
	}
	var retry *time.Timer
	retry = time.AfterFunc(delay, func() {
		m.mu.Lock()
		defer m.mu.Unlock()
		// Stopping a timer does not recall a callback that already waits for
		// the lock.
		if c.retry != retry {
			return
		}
		c.retry = nil
		m.pump(c)
	})
	c.retry = retry
}

func (m *cameraPTZManager) stopped(session *ptzSession, seq uint64, reason string, confirmed bool) {
	m.send(session, seq, &proto.CameraPtzEvent{Event: &proto.CameraPtzEvent_Stopped{
		Stopped: &proto.CameraPtzStopped{Reason: reason, Confirmed: confirmed},
	}})
}

func (m *cameraPTZManager) fail(session *ptzSession, seq uint64, failureClass string) {
	m.send(session, seq, &proto.CameraPtzEvent{Event: &proto.CameraPtzEvent_Failed{
		Failed: &proto.CameraPtzFailed{FailureClass: failureClass},
	}})
}

func (m *cameraPTZManager) send(session *ptzSession, seq uint64, event *proto.CameraPtzEvent) {
	if session == nil || m.emit == nil {
		return
	}
	event.SessionId, event.Seq = session.id, seq
	m.emit(event)
}
