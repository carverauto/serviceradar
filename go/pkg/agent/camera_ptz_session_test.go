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
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
)

const ptzCam = "camera-vendor-1"

func TestCameraPTZHoldIsOneMoveAndOneStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", -40, 0)
		requirePTZMarkers(t, dir, ptzCam)
		for range 16 {
			rig.sleep(250 * time.Millisecond)
			rig.hold("s1", "press-1")
		}
		// A new direction in the same press needs no stop in between.
		rig.move("s1", "press-1", 0, 40)
		rig.stop("s1")
		requirePTZMarkers(t, dir)

		rig.preset("s1", "Loading dock")
		rig.closeSession("s1")
		requirePTZ(t, rig,
			[]string{"0 open", "0 move -40,0,0", "4000 move 0,40,0", "4000 stop", "4000 preset Loading dock"},
			[]string{
				"s1 opened", "s1 applied", "s1 applied", "s1 stopped released true", "s1 applied", "s1 stopped closed true",
			})
		require.Empty(t, rig.manager.cameras)
	})
}

func TestCameraPTZStopsWhenConfirmationsStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.sleep(700 * time.Millisecond)
		rig.hold("s1", "press-1")
		rig.sleep(5 * time.Second)

		// What the network still delivers for that press moves nothing.
		rig.hold("s1", "press-1")
		rig.move("s1", "press-1", 40, 0)
		requirePTZ(t, rig,
			[]string{"0 open", "0 move 40,0,0", "1700 stop"},
			[]string{"s1 opened", "s1 applied", "s1 stopped dead_man true"})

		rig.move("s1", "press-2", 40, 0)
		rig.closeSession("s1")
		requirePTZ(t, rig,
			[]string{"5700 move 40,0,0", "5700 stop"},
			[]string{"s1 applied", "s1 stopped closed true"})
	})
}

func TestCameraPTZSlowCameraGetsTheLatestMoveAndAStopFirst(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.answerWith(func(cameraPTZRequest) string {
			time.Sleep(500 * time.Millisecond)
			return ""
		})
		for pan := int32(1); pan <= 3; pan++ {
			rig.move("s1", "press-1", pan, 0)
		}
		rig.sleep(600 * time.Millisecond)
		rig.move("s1", "press-1", 4, 0)
		rig.stop("s1")
		rig.sleep(2 * time.Second)
		requirePTZ(t, rig,
			[]string{"0 open", "0 move 1,0,0", "500 move 3,0,0", "1000 stop"},
			[]string{"s1 opened", "s1 applied", "s1 applied", "s1 stopped released true"})
	})
}

func TestCameraPTZRetriesAFailedStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		var locators []string
		rig.answerWith(func(request cameraPTZRequest) string {
			locators = append(locators, request.Locator)
			return cameraPTZFailureTimeout
		})
		rig.stop("s1")
		rig.sleep(41 * time.Second)

		requests, events := rig.took()
		require.Equal(t, []string{"s1 opened", "s1 applied", "s1 stopped released false"}, events)
		// Every half second for 30 seconds, then every five.
		require.Len(t, requests, 2+61+2)
		require.Equal(t, []string{"30000 stop", "35000 stop", "40000 stop"}, requests[len(requests)-3:])
		require.Equal(t, "after move 40,0,0", locators[0], "each request carries the locator of the last answer")
		require.Empty(t, locators[len(locators)-1], "a stop that keeps failing looks the camera up again")
		requirePTZMarkers(t, dir, ptzCam)

		rig.answerWith(nil)
		rig.sleep(5 * time.Second)
		requirePTZ(t, rig, []string{"45000 stop"}, []string{"s1 stopped released true"})
		requirePTZMarkers(t, dir)
	})
}

// The runs of an assignment share a compiled plugin, which must last until the
// last stop is accepted and not longer.
func TestCameraPTZReleasesAnAssignmentWithItsLastCamera(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.open("s2", "camera-vendor-2")
		rig.closeSession("s2")
		require.Empty(t, rig.releasedAssignments(), "another camera of the assignment is still controlled")

		rig.move("s1", "press-1", 40, 0)
		rig.answerWith(func(cameraPTZRequest) string { return cameraPTZFailureTimeout })
		rig.closeSession("s1")
		require.Empty(t, rig.releasedAssignments(), "the camera has not accepted its stop")

		rig.answerWith(nil)
		rig.sleep(cameraPTZStopRetry)
		require.Equal(t, []string{"assignment-example"}, rig.releasedAssignments())
	})
}

// Asking again cannot help when the plugin says the camera has no such stop.
func TestCameraPTZGivesUpOnAnUnsupportedStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.answerWith(func(request cameraPTZRequest) string {
			if request.Action == cameraPTZActionStop {
				return cameraPTZFailureUnsupported
			}
			return ""
		})
		rig.open("s1", ptzCam)
		rig.preset("s1", "Loading dock")
		rig.stop("s1")
		rig.sleep(10 * time.Second)
		requirePTZ(t, rig,
			[]string{"0 open", "0 preset Loading dock", "0 stop"},
			[]string{"s1 opened", "s1 applied", "s1 stopped released false"})

		// After a move the camera still counts as moving: closing asks once
		// more, and the marker stays for the next start.
		rig.move("s1", "press-1", 40, 0)
		rig.stop("s1")
		rig.sleep(10 * time.Second)
		rig.closeSession("s1")
		rig.sleep(10 * time.Second)
		requirePTZ(t, rig,
			[]string{"10000 move 40,0,0", "10000 stop", "20000 stop"},
			[]string{"s1 applied", "s1 stopped released false", "s1 stopped closed false"})
		requirePTZMarkers(t, dir, ptzCam)
		require.Empty(t, rig.manager.cameras)
	})
}

// A retry that comes due while its camera is being let go must not touch the
// session that has the camera next.
func TestCameraPTZLateStopRetryLeavesTheNextSession(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.lockWithStopRetryDue()
		rig.manager.endAll(cameraPTZStopStreamLost)
		rig.manager.open(&ptzSession{id: "s2"}, ptzRigKey(ptzCam))
		rig.manager.mu.Unlock()
		synctest.Wait()

		rig.took()
		rig.preset("s2", "Back door")
		_, events := rig.took()
		require.Equal(t, []string{"s2 applied"}, events)
	})
}

func TestCameraPTZLateStopRetryAfterShutdown(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.lockWithStopRetryDue()
		drained := make(chan struct{})
		rig.manager.drained = drained
		rig.manager.endAll(cameraPTZStopShutdown)
		rig.manager.mu.Unlock()
		// The late retry runs now. Closing drained again would panic.
		synctest.Wait()
		<-drained
		require.Empty(t, rig.manager.cameras)
	})
}

// A camera without a session that waits to retry its stop is asked again as
// soon as the agent shuts down, not when the retry comes due.
func TestCameraPTZShutdownRetriesAWaitingStopAtOnce(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	require.NoError(t, cameraPTZMarkers{dir: dir}.add(ptzRigKey(ptzCam)))
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.answerWith(func(cameraPTZRequest) string { return cameraPTZFailureTimeout })
		rig.manager.Recover()
		synctest.Wait()
		requirePTZ(t, rig, []string{"0 stop"}, nil)

		rig.answerWith(nil)
		rig.manager.Shutdown()
		requirePTZ(t, rig, []string{"0 stop"}, nil)
		requirePTZMarkers(t, dir)
		require.Empty(t, rig.manager.cameras)
	})
}

// Once Shutdown abandons after its wait limit, an in-flight failed stop that
// finishes later must not schedule a new retry timer or send another stop.
func TestCameraPTZAbandonedShutdownDoesNotRescheduleLateFailedStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.took()

		rig.answerWith(func(cameraPTZRequest) string {
			time.Sleep(cameraPTZShutdownWait + time.Second)
			return cameraPTZFailureTimeout
		})
		rig.manager.Shutdown()
		require.Equal(t, cameraPTZShutdownWait, time.Since(rig.started))

		// Let the in-flight stop finish failing and pass well beyond the retry delay.
		rig.sleep(10 * time.Second)
		requests, _ := rig.took()
		require.Equal(t, []string{"0 stop"}, requests)
		requirePTZMarkers(t, dir, ptzCam)

		rig.manager.mu.Lock()
		c := rig.manager.cameras[ptzRigKey(ptzCam)]
		require.NotNil(t, c)
		require.Nil(t, c.retry)
		rig.manager.mu.Unlock()
	})
}

// A move whose in-motion marker cannot be written is refused before reaching
// the camera and leaves no stop owed.
func TestCameraPTZMoveRefusedWhenMarkerCannotBeWritten(t *testing.T) {
	t.Parallel()
	notADir := filepath.Join(t.TempDir(), "not-a-dir")
	require.NoError(t, os.WriteFile(notADir, []byte("occupied"), 0o600))
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(notADir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.sleep(5 * time.Second)
		rig.closeSession("s1")
		requirePTZ(t, rig,
			[]string{"0 open"},
			[]string{"s1 opened", "s1 failed ptz_unsupported", "s1 stopped closed true"})
		require.Empty(t, rig.manager.cameras)
	})
}

// A camera that refused the move never moved, so there is nothing to stop.
func TestCameraPTZRefusedMoveOwesNoStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.answerWith(func(cameraPTZRequest) string { return "ptz_not_permitted" })
		rig.move("s1", "press-1", 40, 0)
		requirePTZMarkers(t, dir)
		rig.sleep(5 * time.Second)
		rig.stop("s1")
		requirePTZ(t, rig,
			[]string{"0 open", "0 move 40,0,0"},
			[]string{"s1 opened", "s1 failed ptz_not_permitted", "s1 stopped released true"})

		// After a timeout it may be moving.
		rig.answerWith(func(request cameraPTZRequest) string {
			if request.Action == cameraPTZActionMove {
				return cameraPTZFailureTimeout
			}
			return ""
		})
		rig.move("s1", "press-2", 40, 0)
		requirePTZMarkers(t, dir, ptzCam)
		rig.stop("s1")
		requirePTZ(t, rig,
			[]string{"5000 move 40,0,0", "5000 stop"},
			[]string{"s1 failed timeout", "s1 stopped released true"})
	})
}

func TestCameraPTZStreamLossStopsEveryCamera(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.manager.StreamLost()
		synctest.Wait()
		requests, _ := rig.took()
		require.Equal(t, []string{"0 open", "0 move 40,0,0", "0 stop"}, requests)
		require.Empty(t, rig.manager.cameras)
	})
}

func TestCameraPTZShutdownWaitsForTheStop(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.answerWith(func(cameraPTZRequest) string {
			time.Sleep(time.Second)
			return ""
		})
		rig.manager.Shutdown()
		require.Equal(t, time.Second, time.Since(rig.started))
		requirePTZMarkers(t, dir)
		rig.took()

		rig.open("s2", ptzCam)
		requirePTZ(t, rig, nil, nil)
	})
}

func TestCameraPTZRestartStopsAMarkedCameraFirst(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		// The first agent cannot reach the camera to stop it before it exits.
		first := newPTZRig(dir)
		first.open("s1", ptzCam)
		first.move("s1", "press-1", 40, 0)
		first.answerWith(func(cameraPTZRequest) string { return "connect_failed" })
		first.manager.Shutdown()
		require.Equal(t, cameraPTZShutdownWait, time.Since(first.started))
		requirePTZMarkers(t, dir, ptzCam)

		second := newPTZRig(dir)
		second.answerWith(func(cameraPTZRequest) string {
			time.Sleep(100 * time.Millisecond)
			return ""
		})
		second.manager.Recover()
		second.open("s2", ptzCam)
		second.sleep(time.Second)
		requirePTZ(t, second, []string{"0 stop", "100 open"}, []string{"s2 opened"})
		requirePTZMarkers(t, dir)
	})
}

func TestCameraPTZOpenFailsWhileTheOwedStopFails(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	require.NoError(t, cameraPTZMarkers{dir: dir}.add(cameraPTZKey{AssignmentID: "assignment-example", VendorCameraID: ptzCam}))
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.answerWith(func(cameraPTZRequest) string {
			time.Sleep(100 * time.Millisecond)
			return cameraPTZFailureTimeout
		})
		rig.manager.Recover()
		rig.open("s1", ptzCam)
		rig.sleep(200 * time.Millisecond)
		requirePTZ(t, rig, []string{"0 stop"}, []string{"s1 failed timeout"})
		rig.manager.Shutdown()
	})
}

func TestCameraPTZNewestSessionWins(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.took()
		rig.open("s2", ptzCam)
		rig.hold("s1", "press-1")
		requirePTZ(t, rig,
			[]string{"0 stop", "0 open"},
			[]string{"s1 stopped superseded false", "s2 opened", "s1 failed session_unknown"})

		rig.move("s2", "press-2", 0, 40)
		rig.hold("s2", "press-2")
		rig.stop("s2")
		requirePTZ(t, rig,
			[]string{"0 move 0,40,0", "0 stop"},
			[]string{"s2 applied", "s2 stopped released true"})
	})
}

func TestCameraPTZHoldsFourSessions(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		for i := range 5 {
			rig.open(fmt.Sprintf("s%d", i), fmt.Sprintf("camera-vendor-%d", i))
		}
		_, events := rig.took()
		require.Equal(t, []string{"s0 opened", "s1 opened", "s2 opened", "s3 opened", "s4 failed too_many_sessions"}, events)

		rig.closeSession("s0")
		rig.open("s5", "camera-vendor-5")
		_, events = rig.took()
		require.Equal(t, []string{"s0 stopped closed true", "s5 opened"}, events)
	})
}
