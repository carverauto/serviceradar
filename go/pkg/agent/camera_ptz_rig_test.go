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
	"fmt"
	"strconv"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/carverauto/serviceradar/proto"
)

// ptzRig is a session manager with a camera that answers at once, inside a
// synctest bubble: every wait below runs on the bubble's clock.
type ptzRig struct {
	manager *cameraPTZManager
	started time.Time
	seq     uint64

	mu       sync.Mutex
	requests []string // "<ms since start> <request>"
	events   []string
	released []string // assignments nobody controls a camera of any more
	// answer decides a request's failure class and may block to be slow.
	answer func(cameraPTZRequest) string
	// revision is that of the assignment every camera belongs to.
	revision string
}

func newPTZRig(markerDir string) *ptzRig {
	rig := &ptzRig{started: time.Now(), revision: "revision-1"}
	rig.manager = newCameraPTZManager(rig.run, rig.release, rig.assignmentRevision, markerDir, logger.NewTestLogger())
	rig.manager.StreamOpened(rig.record)
	return rig
}

func (r *ptzRig) run(_ context.Context, _ string, request cameraPTZRequest) cameraPTZDocument {
	name := request.Action
	switch request.Action {
	case cameraPTZActionMove:
		name = fmt.Sprintf("move %d,%d,%d", request.Pan, request.Tilt, request.Zoom)
	case cameraPTZActionPreset:
		name = "preset " + request.PresetID
	}
	r.mu.Lock()
	r.requests = append(r.requests, strconv.FormatInt(time.Since(r.started).Milliseconds(), 10)+" "+name)
	answer := r.answer
	r.mu.Unlock()

	if answer != nil {
		if class := answer(request); class != "" {
			return cameraPTZDocument{FailureClass: class}
		}
	}
	return cameraPTZDocument{Locator: "after " + name, Capabilities: []byte(`{"pan_tilt":true}`)}
}

func (r *ptzRig) release(assignmentID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.released = append(r.released, assignmentID)
}

func (r *ptzRig) assignmentRevision(string) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.revision
}

func (r *ptzRig) record(event *proto.CameraPtzEvent) {
	text := event.GetSessionId() + " "
	switch event.GetEvent().(type) {
	case *proto.CameraPtzEvent_Opened:
		text += "opened"
	case *proto.CameraPtzEvent_Prepared:
		text += "prepared"
	case *proto.CameraPtzEvent_Applied:
		text += "applied"
	case *proto.CameraPtzEvent_Stopped:
		text += fmt.Sprintf("stopped %s %t", event.GetStopped().GetReason(), event.GetStopped().GetConfirmed())
	case *proto.CameraPtzEvent_Failed:
		text += "failed " + event.GetFailed().GetFailureClass()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.events = append(r.events, text)
}

// send delivers one frame and lets everything it causes happen.
func (r *ptzRig) send(session string, frame *proto.CameraPtzRequest) {
	r.seq++
	frame.SessionId, frame.Seq = session, r.seq
	r.manager.Handle(frame)
	synctest.Wait()
}

func (r *ptzRig) open(session, camera string) {
	r.send(session, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Open{
		Open: &proto.CameraPtzOpen{PluginAssignmentId: ptzRigKey(camera).AssignmentID, VendorCameraId: camera},
	}})
}

func (r *ptzRig) prepare(asker, camera string) {
	r.send(asker, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Prepare{
		Prepare: &proto.CameraPtzOpen{PluginAssignmentId: ptzRigKey(camera).AssignmentID, VendorCameraId: camera},
	}})
}

func (r *ptzRig) move(session, hold string, pan, tilt int32) {
	r.send(session, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Move{
		Move: &proto.CameraPtzMove{HoldId: hold, Pan: pan, Tilt: tilt},
	}})
}

func (r *ptzRig) hold(session, hold string) {
	r.send(session, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Hold{Hold: &proto.CameraPtzHold{HoldId: hold}}})
}

func (r *ptzRig) stop(session string) {
	r.send(session, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Stop{Stop: &proto.CameraPtzStop{}}})
}

func (r *ptzRig) preset(session, id string) {
	r.send(session, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Preset{Preset: &proto.CameraPtzGotoPreset{PresetId: id}}})
}

func (r *ptzRig) closeSession(session string) {
	r.send(session, &proto.CameraPtzRequest{Action: &proto.CameraPtzRequest_Close{Close: &proto.CameraPtzClose{}}})
}

func ptzRigKey(camera string) cameraPTZKey {
	return cameraPTZKey{AssignmentID: "assignment-example", VendorCameraID: camera}
}

// lockWithStopRetryDue returns with the manager's lock held and the retry of a
// failed stop already fired, so that its callback waits for the lock.
func (r *ptzRig) lockWithStopRetryDue() {
	r.answerWith(func(request cameraPTZRequest) string {
		if request.Action == cameraPTZActionStop {
			return cameraPTZFailureTimeout
		}
		return ""
	})
	r.open("s1", ptzCam)
	r.preset("s1", "Loading dock")
	r.stop("s1")

	r.manager.mu.Lock()
	retry := r.manager.cameras[ptzRigKey(ptzCam)].retry
	time.Sleep(cameraPTZStopRetry)
	// Both timers are due at the same instant, in no fixed order. Stop reports
	// whether the retry has yet to fire; if so, let it come due again.
	for retry.Stop() {
		retry.Reset(cameraPTZStopRetry)
		time.Sleep(cameraPTZStopRetry)
	}
}

// sleep advances the clock and lets everything due by then happen.
func (r *ptzRig) sleep(d time.Duration) {
	time.Sleep(d)
	synctest.Wait()
}

func (r *ptzRig) answerWith(answer func(cameraPTZRequest) string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.answer = answer
}

// assign changes the assignment.
func (r *ptzRig) assign(revision string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.revision = revision
}

// took returns and clears what the camera and core received.
func (r *ptzRig) took() (requests, events []string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	requests, events = r.requests, r.events
	r.requests, r.events = nil, nil
	return requests, events
}

// releasedAssignments returns a copy of the assignments released so far.
func (r *ptzRig) releasedAssignments() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.released...)
}

func requirePTZ(t *testing.T, rig *ptzRig, wantRequests, wantEvents []string) {
	t.Helper()
	requests, events := rig.took()
	require.Equal(t, wantRequests, requests)
	require.Equal(t, wantEvents, events)
}

func requirePTZMarkers(t *testing.T, dir string, cameras ...string) {
	t.Helper()
	keys, err := cameraPTZMarkers{dir: dir}.load()
	require.NoError(t, err)
	marked := make([]string, 0, len(keys))
	for _, key := range keys {
		marked = append(marked, key.VendorCameraID)
	}
	require.ElementsMatch(t, cameras, marked)
}
