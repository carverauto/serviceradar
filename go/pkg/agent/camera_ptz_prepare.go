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
	"time"

	"github.com/carverauto/serviceradar/proto"
)

// A page that shows a camera asks for it to be prepared, so that taking control
// later needs no camera request. Preparing makes the read-only requests of an
// open and keeps their answer. It is no session and does not move the camera.
const (
	// Each prepared camera may keep the compiled plugin of its assignment.
	maxCameraPTZPrepared = 16
	maxCameraPTZReads    = 4

	// cameraPTZPreparedFor is how long a camera stays prepared after a page last
	// asked. Pages ask every 15 seconds, so after three missed times the page is
	// gone, and its camera makes room for another one when there are too many.
	cameraPTZPreparedFor = 3 * time.Minute
	cameraPTZPageGone    = 45 * time.Second

	// A camera whose page stays open is read again now and then: its presets may
	// be renamed, and its address may pass to another camera.
	cameraPTZReadAgain  = 10 * time.Minute
	cameraPTZKeptMaxAge = 15 * time.Minute
	// Repeating a refused login every 15 seconds could lock the account.
	cameraPTZRetryFailedRead = time.Minute
)

// ptzPrepared is one camera that open pages asked to prepare.
type ptzPrepared struct {
	key cameraPTZKey
	// state is the last answer of the camera, also a failure; nil without one.
	state   *ptzCameraState
	due     bool
	reading bool
	waiting []*ptzSession
	askedAt time.Time
	expiry  *time.Timer
}

// ptzCameraState is what one read of a camera returned, under the revision of
// the assignment that it ran with.
type ptzCameraState struct {
	document cameraPTZDocument
	revision string
	readAt   time.Time
}

// prepare answers from what is kept, or reads the camera once for everyone who
// asks meanwhile.
func (m *cameraPTZManager) prepare(asker *ptzSession, key cameraPTZKey) {
	if key.AssignmentID == "" || key.VendorCameraID == "" {
		m.fail(asker, asker.seq, cameraPTZFailureAssignmentNotFound)
		return
	}
	slot := m.prepared[key]
	if slot == nil {
		if !m.makeRoom() {
			m.fail(asker, asker.seq, cameraPTZFailureTooManySessions)
			return
		}
		slot = m.addPrepared(key)
	}
	slot.askedAt = time.Now()
	slot.expiry.Reset(cameraPTZPreparedFor)

	state := m.current(slot)
	switch {
	case state == nil,
		state.document.FailureClass != "" && time.Since(state.readAt) >= cameraPTZRetryFailedRead,
		time.Since(state.readAt) >= cameraPTZKeptMaxAge:
		slot.waiting = append(slot.waiting, asker)
		slot.due = !slot.reading
	default:
		m.answerPrepare(asker, state.document)
		slot.due = slot.due || !slot.reading && time.Since(state.readAt) >= cameraPTZReadAgain
	}
	m.readDue()
}

func (m *cameraPTZManager) addPrepared(key cameraPTZKey) *ptzPrepared {
	slot := &ptzPrepared{key: key}
	slot.expiry = time.AfterFunc(cameraPTZPreparedFor, func() {
		m.mu.Lock()
		defer m.mu.Unlock()
		// A page may have asked while this waited for the lock.
		if m.prepared[key] == slot && time.Since(slot.askedAt) >= cameraPTZPreparedFor {
			m.unprepare(slot)
		}
	})
	m.prepared[key] = slot
	return slot
}

func (m *cameraPTZManager) unprepare(slot *ptzPrepared) {
	slot.expiry.Stop()
	delete(m.prepared, slot.key)
	m.releaseUnused(slot.key.AssignmentID)
}

func (m *cameraPTZManager) makeRoom() bool {
	if len(m.prepared) < maxCameraPTZPrepared {
		return true
	}
	var oldest *ptzPrepared
	for _, slot := range m.prepared {
		if oldest == nil || slot.askedAt.Before(oldest.askedAt) {
			oldest = slot
		}
	}
	if time.Since(oldest.askedAt) < cameraPTZPageGone {
		return false
	}
	m.unprepare(oldest)
	return true
}

// current is what was read with the assignment as it is now, or nil.
func (m *cameraPTZManager) current(slot *ptzPrepared) *ptzCameraState {
	if slot == nil || slot.state == nil || slot.state.revision == "" ||
		slot.state.revision != m.revision(slot.key.AssignmentID) {
		return nil
	}
	return slot.state
}

func (m *cameraPTZManager) readDue() {
	for _, slot := range m.prepared {
		if m.reads >= maxCameraPTZReads {
			return
		}
		if slot.due {
			m.read(slot)
		}
	}
}

func (m *cameraPTZManager) read(slot *ptzPrepared) {
	slot.due, slot.reading = false, true
	m.reads++
	state := &ptzCameraState{revision: m.revision(slot.key.AssignmentID)}
	started := time.Now()
	go func() {
		state.document = m.execute(slot.key, cameraPTZRequest{
			Action: cameraPTZActionOpen, VendorCameraID: slot.key.VendorCameraID,
		})
		m.logRun(slot.key, "prepare", state.document.FailureClass, time.Since(started), false)

		m.mu.Lock()
		defer m.mu.Unlock()
		m.reads--
		if m.drained != nil {
			return
		}
		state.readAt = time.Now()
		m.finishRead(slot, state)
		m.readDue()
	}()
}

func (m *cameraPTZManager) finishRead(slot *ptzPrepared, state *ptzCameraState) {
	slot.reading, slot.state = false, state
	for _, asker := range slot.waiting {
		m.answerPrepare(asker, state.document)
	}
	slot.waiting = nil
	if m.prepared[slot.key] != slot {
		m.releaseUnused(slot.key.AssignmentID)
	}

	c := m.cameras[slot.key]
	if c == nil {
		return
	}
	// An open that waited for this has its answer, whichever it is.
	if c.open != nil && c.stop == nil && state.document.FailureClass != "" && m.current(slot) != nil {
		m.failOpen(c, c.open.seq, state.document.FailureClass)
	}
	m.pump(c)
}

func (m *cameraPTZManager) answerPrepare(asker *ptzSession, document cameraPTZDocument) {
	if document.FailureClass != "" {
		m.fail(asker, asker.seq, document.FailureClass)
		return
	}
	m.send(asker, asker.seq, &proto.CameraPtzEvent{Event: &proto.CameraPtzEvent_Prepared{Prepared: document.opened()}})
}

// openPrepared opens a session from what is kept, without a camera request. It
// also reports true while the camera is being read, whose answer the open gets.
func (m *cameraPTZManager) openPrepared(c *ptzCamera) bool {
	slot := m.prepared[c.key]
	state := m.current(slot)
	if state == nil || state.document.FailureClass != "" || time.Since(state.readAt) >= cameraPTZKeptMaxAge {
		return slot != nil && slot.reading
	}
	command := c.open
	c.open = nil
	m.finishOpen(c, command, state.document)
	c.kept, c.unproven = state, true
	m.pump(c)
	return true
}

// accepted records that the camera acted on a command. The plugin may return a
// newer locator with it, which the next session can start from too.
func (c *ptzCamera) accepted(locator string) {
	c.unproven, c.relocate = false, false
	if locator == "" {
		return
	}
	c.locator = locator
	if c.kept != nil {
		c.kept.document.Locator = locator
	}
}

func (m *cameraPTZManager) dropKept(c *ptzCamera) {
	if slot := m.prepared[c.key]; slot != nil && c.kept != nil && slot.state == c.kept {
		slot.state = nil
	}
	c.kept = nil
}

// keptWasWrong drops what a session was opened with when the camera did not
// accept the first command sent with it. It reports whether the command is tried
// again after a new lookup; one that the operator has let go of is not.
func (m *cameraPTZManager) keptWasWrong(c *ptzCamera, command *ptzCommand, failureClass string) bool {
	switch failureClass {
	case "":
		return false
	case cameraPTZFailurePresetNotFound:
		m.dropKept(c)
		c.unproven = false
		return false
	case cameraPTZFailureControlQueue:
		return false
	}
	if !c.unproven {
		return false
	}
	m.dropKept(c)
	c.unproven, c.relocate = false, true
	if c.next == nil && c.stop == nil && c.session == command.session {
		c.next = command
	}
	return true
}

// finishRelocate ends the lookup made before a command. After a failure the
// next command makes it again.
func (m *cameraPTZManager) finishRelocate(c *ptzCamera, document cameraPTZDocument) {
	c.locator = document.Locator
	c.relocate = document.FailureClass != ""
	if !c.relocate || c.next == nil {
		return
	}
	command := c.next
	c.next = nil
	if !c.moving {
		c.dropHold()
	}
	m.fail(command.session, command.seq, document.FailureClass)
}
