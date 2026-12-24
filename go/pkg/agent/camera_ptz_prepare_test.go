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
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
)

func TestCameraPTZPreparedCameraOpensWithoutARequest(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		var locators []string
		rig.answerWith(func(request cameraPTZRequest) string {
			locators = append(locators, request.Locator)
			time.Sleep(100 * time.Millisecond)
			return ""
		})
		rig.prepare("page-1", ptzCam)
		rig.prepare("page-2", ptzCam)
		rig.sleep(100 * time.Millisecond)
		rig.prepare("page-3", ptzCam)
		requirePTZ(t, rig, []string{"0 open"}, []string{"page-1 prepared", "page-2 prepared", "page-3 prepared"})
		requirePTZMarkers(t, dir)

		// It gave nobody control.
		rig.move("page-1", "press-1", 40, 0)
		requirePTZ(t, rig, nil, []string{"page-1 failed session_unknown"})

		rig.open("s1", ptzCam)
		requirePTZ(t, rig, nil, []string{"s1 opened"})
		rig.move("s1", "press-1", 40, 0)
		rig.closeSession("s1")
		rig.sleep(time.Second)
		requirePTZ(t, rig, []string{"100 move 40,0,0", "200 stop"}, []string{"s1 stopped closed true"})

		// The next session continues where that one ended.
		rig.open("s2", ptzCam)
		rig.move("s2", "press-1", 40, 0)
		rig.sleep(100 * time.Millisecond)
		require.Equal(t, []string{"", "after open", "after move 40,0,0", "after stop"}, locators)
	})
}

func TestCameraPTZOpenWaitsForAPreparationInFlight(t *testing.T) {
	t.Parallel()
	for name, tc := range map[string]struct {
		failure  string
		requests []string
		events   []string
	}{
		"answered": {"", []string{"0 open", "100 move 40,0,0"}, []string{"page-1 prepared", "s1 opened", "s1 applied"}},
		"refused": {
			cameraPTZFailureAuthentication, []string{"0 open"},
			[]string{"page-1 failed authentication", "s1 failed authentication", "s1 failed session_unknown"},
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			dir := t.TempDir()
			synctest.Test(t, func(t *testing.T) {
				rig := newPTZRig(dir)
				rig.answerWith(func(request cameraPTZRequest) string {
					if request.Action == cameraPTZActionOpen {
						time.Sleep(100 * time.Millisecond)
					}
					return tc.failure
				})
				rig.prepare("page-1", ptzCam)
				rig.open("s1", ptzCam)
				rig.sleep(100 * time.Millisecond)
				rig.move("s1", "press-1", 40, 0)
				requirePTZ(t, rig, tc.requests, tc.events)
			})
		})
	}
}

func TestCameraPTZStaysPreparedWhileAPageAsks(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.prepare("page-1", ptzCam)
		for range 5 {
			rig.sleep(2 * time.Minute)
			rig.prepare("page-1", ptzCam)
		}
		requests, _ := rig.took()
		require.Equal(t, []string{"0 open", "600000 open"}, requests, "an open page has the camera read again every ten minutes")
		require.Empty(t, rig.releasedAssignments())

		rig.sleep(cameraPTZPreparedFor)
		require.Equal(t, []string{"assignment-example"}, rig.releasedAssignments())
		rig.open("s1", ptzCam)
		requirePTZ(t, rig, []string{"780000 open"}, []string{"s1 opened"})
	})
}

func TestCameraPTZPreparationEndsWithItsAssignment(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.prepare("page-1", ptzCam)
		rig.assign("revision-2")
		rig.open("s1", ptzCam)
		requirePTZ(t, rig, []string{"0 open", "0 open"}, []string{"page-1 prepared", "s1 opened"})
	})
}

// What was kept may have become wrong: another address, account or camera.
func TestCameraPTZLooksTheCameraUpAgainWhenWhatWasKeptIsWrong(t *testing.T) {
	t.Parallel()
	for _, class := range []string{
		cameraPTZFailureAssignmentNotFound, cameraPTZFailureNotPermitted, cameraPTZFailureConnectFailed,
		cameraPTZFailureTimeout, cameraPTZFailureUnsupported,
	} {
		t.Run(class, func(t *testing.T) {
			t.Parallel()
			dir := t.TempDir()
			synctest.Test(t, func(t *testing.T) {
				rig := newPTZRig(dir)
				rig.prepare("page-1", ptzCam)
				wrong := true
				rig.answerWith(func(request cameraPTZRequest) string {
					if request.Action == cameraPTZActionOpen {
						wrong = false
						time.Sleep(500 * time.Millisecond)
					}
					if wrong {
						return class
					}
					return ""
				})
				rig.open("s1", ptzCam)
				rig.move("s1", "press-1", 40, 0)
				rig.sleep(500 * time.Millisecond)
				rig.stop("s1")
				requirePTZ(t, rig,
					[]string{"0 open", "0 move 40,0,0", "0 open", "500 move 40,0,0", "500 stop"},
					[]string{"page-1 prepared", "s1 opened", "s1 applied", "s1 stopped released true"})

				// The next page does not get the wrong answer either.
				rig.prepare("page-2", ptzCam)
				rig.sleep(500 * time.Millisecond)
				requirePTZ(t, rig, []string{"500 open"}, []string{"page-2 prepared"})
			})
		})
	}
}

func TestCameraPTZReleasedPressIsNotSentAfterTheNewLookup(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.prepare("page-1", ptzCam)
		rig.answerWith(func(request cameraPTZRequest) string {
			if request.Action == cameraPTZActionOpen {
				time.Sleep(500 * time.Millisecond)
				return ""
			}
			return cameraPTZFailureAssignmentNotFound
		})
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.stop("s1")
		rig.sleep(5 * time.Second)
		requirePTZ(t, rig,
			[]string{"0 open", "0 move 40,0,0", "0 open"},
			[]string{"page-1 prepared", "s1 opened", "s1 stopped released true"})
	})
}

func TestCameraPTZStopLooksTheCameraUpAgainWhenWhatWasKeptIsWrong(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.prepare("page-1", ptzCam)
		rig.answerWith(func(request cameraPTZRequest) string {
			// The camera got the move, but its answer was lost.
			if request.Locator != "" {
				time.Sleep(100 * time.Millisecond)
				return cameraPTZFailureTimeout
			}
			return ""
		})
		rig.open("s1", ptzCam)
		rig.move("s1", "press-1", 40, 0)
		rig.stop("s1")
		rig.sleep(time.Second)
		requirePTZ(t, rig,
			[]string{"0 open", "0 move 40,0,0", "100 stop", "700 stop"},
			[]string{"page-1 prepared", "s1 opened", "s1 stopped released false", "s1 stopped released true"})
	})
}

func TestCameraPTZMissingPresetIsReportedAndTheListReadAgain(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.prepare("page-1", ptzCam)
		rig.answerWith(func(request cameraPTZRequest) string {
			if request.Action == cameraPTZActionPreset {
				return cameraPTZFailurePresetNotFound
			}
			return ""
		})
		rig.open("s1", ptzCam)
		rig.preset("s1", "Loading dock")
		rig.prepare("page-1", ptzCam)
		requirePTZ(t, rig,
			[]string{"0 open", "0 preset Loading dock", "0 open"},
			[]string{"page-1 prepared", "s1 opened", "s1 failed preset_not_found", "page-1 prepared"})
	})
}

func TestCameraPTZFailedPreparationIsNotRepeatedAtOnce(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.answerWith(func(cameraPTZRequest) string { return cameraPTZFailureAuthentication })
		for range 4 {
			rig.prepare("page-1", ptzCam)
			rig.sleep(15 * time.Second)
		}
		requests, _ := rig.took()
		require.Equal(t, []string{"0 open"}, requests)

		// Taking control always asks the camera.
		rig.answerWith(nil)
		rig.open("s1", ptzCam)
		rig.prepare("page-1", ptzCam)
		requirePTZ(t, rig, []string{"60000 open", "60000 open"}, []string{"s1 opened", "page-1 prepared"})
	})
}

func TestCameraPTZPreparesABoundedNumberOfCameras(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.answerWith(func(cameraPTZRequest) string {
			time.Sleep(100 * time.Millisecond)
			return ""
		})
		for n := range maxCameraPTZPrepared {
			rig.prepare("page-1", fmt.Sprintf("camera-%d", n))
		}
		requests, _ := rig.took()
		require.Len(t, requests, maxCameraPTZReads, "at once")
		rig.sleep(time.Second)
		requests, _ = rig.took()
		require.Len(t, requests, maxCameraPTZPrepared-maxCameraPTZReads, "in turn")

		rig.prepare("page-2", ptzCam)
		requirePTZ(t, rig, nil, []string{"page-2 failed too_many_sessions"})

		// The pages that showed the other cameras are gone.
		rig.sleep(cameraPTZPageGone)
		rig.prepare("page-2", ptzCam)
		rig.sleep(100 * time.Millisecond)
		_, events := rig.took()
		require.Equal(t, []string{"page-2 prepared"}, events)
		require.Len(t, rig.manager.prepared, maxCameraPTZPrepared)
	})
}

func TestCameraPTZNeverUsesPreparedStateAfterFifteenMinutes(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) {
		rig := newPTZRig(dir)
		rig.prepare("page-1", ptzCam)
		for range 4 {
			rig.sleep(2 * time.Minute)
			rig.prepare("page-1", ptzCam)
		}
		// Hold every read slot past 15 minutes so the 10-minute background
		// refresh cannot run before the kept state ages out.
		rig.answerWith(func(request cameraPTZRequest) string {
			if request.VendorCameraID != ptzCam {
				time.Sleep(8 * time.Minute)
			}
			return ""
		})
		for i := range maxCameraPTZReads {
			rig.prepare("other-page", fmt.Sprintf("slow-cam-%d", i))
		}
		for range 3 {
			rig.sleep(2 * time.Minute)
			rig.prepare("page-1", ptzCam)
		}
		// At 14 minutes the kept state was still returned.
		_, _ = rig.took()

		// At 15 minutes open must ask the camera rather than use the stale state.
		rig.sleep(time.Minute)
		rig.open("s1", ptzCam)
		requirePTZ(t, rig, []string{"900000 open"}, []string{"s1 opened"})

		// And prepare waits for a fresh read instead of answering with stale state.
		rig.prepare("page-2", ptzCam)
		requirePTZ(t, rig, nil, nil)
		rig.sleep(time.Minute)
		requests, events := rig.took()
		require.Equal(t, []string{"960000 open"}, requests)
		require.ElementsMatch(t, []string{
			"other-page prepared",
			"other-page prepared",
			"other-page prepared",
			"other-page prepared",
			"page-2 prepared",
		}, events)
	})
}
