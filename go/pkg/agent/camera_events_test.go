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
	"crypto/tls"
	"errors"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
)

const (
	eventsCamA = "192.0.2.10"
	eventsCamB = "192.0.2.11"
)

var errEventsRigPlugin = errors.New("invented plugin failure")

func inEventsRig(t *testing.T, test func(*eventsRig), hosts ...string) {
	t.Helper()
	dir := t.TempDir()
	synctest.Test(t, func(t *testing.T) { test(newEventsRig(t, dir, hosts...)) })
}

func TestCameraEventsResumeAfterTheConnectionIsLost(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		require.Empty(t, rig.disconnected())
		rig.say("alarm-on", "alarm-off")
		require.Equal(t, []string{
			eventsCamA + ` alarm-on after ""`,
			eventsCamA + ` alarm-off after "alarm-on"`,
		}, rig.tookEvents())
		rig.tookAttempts(eventsCamA)

		// Two dials an attempt once it answers: one for the challenge.
		rig.edit(func() { rig.devices[eventsCamA].unreachable = eventsRigRefuses })
		rig.drop()
		lost := int(time.Since(rig.started).Seconds())
		rig.sleep(200 * time.Second)
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureUnreachable}, rig.disconnected())
		attempts := rig.tookAttempts(eventsCamA)
		delays := make([]int, 0, len(attempts))
		for _, at := range attempts {
			delays = append(delays, at-lost)
			lost = at
		}
		require.Equal(t, []int{1, 2, 4, 8, 16, 32, 60, 60}, delays)

		rig.edit(func() { rig.devices[eventsCamA].unreachable = "" })
		rig.sleep(time.Minute)
		require.Empty(t, rig.disconnected())
		rig.edit(func() {
			require.Equal(t, []string{"", "alarm-on alarm-off"}, rig.devices[eventsCamA].resumed,
				"the plugin gets back what it knew, to tell what changed")
		})

		// It was connected for a while, so the next loss starts from the shortest delay.
		rig.sleep(2 * time.Minute)
		rig.tookAttempts(eventsCamA)
		rig.drop()
		lost = int(time.Since(rig.started).Seconds())
		rig.sleep(2 * time.Second)
		require.Equal(t, []int{lost + 1, lost + 1}, rig.tookAttempts(eventsCamA))
	}, eventsCamA)
}

func TestCameraEventsUnreachableDeviceHoldsBackNoOther(t *testing.T) {
	t.Parallel()
	// More silent devices than there are concurrent connect runs.
	hosts := []string{"192.0.2.21", "192.0.2.22", "192.0.2.23", "192.0.2.24", "192.0.2.25", eventsCamA}
	silent := hosts[:5]
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.edit(func() {
			for _, host := range silent {
				rig.devices[host].unreachable = eventsRigSilent
			}
		})
		rig.assign("revision-1")
		rig.say("alarm-on")
		require.Equal(t, []string{eventsCamA + ` alarm-on after ""`}, rig.tookEvents())
		require.Equal(t, 1, rig.manager.cameraEvents.listener(eventsRigAssignment).status().Connected)
	}, hosts...)
}

func TestCameraEventsRefusedLoginIsRepeatedRarely(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.edit(func() { rig.devices[eventsCamA].password = "another-login" })
		rig.assign("revision-1")
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureAuthentication}, rig.disconnected())
		rig.sleep(11 * time.Minute)
		require.Equal(t, []int{0, 0, 300, 300, 600, 600}, rig.tookAttempts(eventsCamA))
	}, eventsCamA)
}

func TestCameraEventsDeviceThatStopsAnsweringIsNoticed(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		rig.sleep(10 * time.Minute)
		require.Len(t, rig.tookAttempts(eventsCamA), 2, "a quiet device that answers pings stays connected")

		rig.edit(func() { rig.devices[eventsCamA].noPong = true })
		rig.drop()
		rig.sleep(5 * time.Second)
		require.Empty(t, rig.disconnected())
		rig.tookAttempts(eventsCamA)
		rig.sleep(cameraEventsDeadAfter + 10*time.Second)
		require.NotEmpty(t, rig.tookAttempts(eventsCamA))
	}, eventsCamA)
}

func TestCameraEventsFollowTheAssignment(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		rig.say("alarm-on")
		require.Len(t, rig.tookAttempts(eventsCamA), 2)

		rig.assign("revision-1")
		require.Empty(t, rig.tookAttempts(eventsCamA), "an unchanged assignment keeps its connection")

		rig.assign("revision-2")
		require.Len(t, rig.tookAttempts(eventsCamA), 2)
		require.Equal(t, 1, rig.openSockets(eventsCamA))
		require.Equal(t, 1, rig.engineConnections())
		rig.edit(func() {
			require.Equal(t, []string{"", "alarm-on"}, rig.devices[eventsCamA].resumed,
				"a config change does not make the plugin forget the device")
		})

		rig.assign("")
		require.Zero(t, rig.openSockets(eventsCamA))
		require.Zero(t, rig.engineConnections())
		rig.sleep(10 * time.Minute)
		require.Empty(t, rig.tookAttempts(eventsCamA))
	}, eventsCamA)
}

func TestCameraEventsWaitWhileTheyCannotBeStored(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		rig.edit(func() {
			rig.fail = func(cameraEventsRequest) (string, error) { return cameraEventsFailureEmit, nil }
		})
		rig.say("alarm-on", "alarm-off")
		rig.sleep(5 * time.Minute)
		require.Empty(t, rig.tookEvents())

		rig.edit(func() { rig.fail = nil })
		rig.sleep(2 * time.Minute)
		require.Equal(t, []string{
			eventsCamA + ` alarm-on after ""`,
			eventsCamA + ` alarm-off after "alarm-on"`,
		}, rig.tookEvents())
	}, eventsCamA)
}

func TestCameraEventsMessageThatBreaksThePluginIsDroppedAlone(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		rig.edit(func() {
			rig.fail = func(request cameraEventsRequest) (string, error) {
				for _, device := range request.Devices {
					if slices.Contains(device.Messages, "broken") {
						return "", errEventsRigPlugin
					}
				}
				return "", nil
			}
		})
		rig.say("alarm-on", "broken", "alarm-off")
		rig.sleep(time.Minute)
		require.Equal(t, []string{
			eventsCamA + ` alarm-on after ""`,
			eventsCamA + ` alarm-off after "alarm-on"`,
		}, rig.tookEvents())
	}, eventsCamA)
}

func TestCameraEventsIsolatedPluginFailuresDropNothingWhileTheyCannotBeStored(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		runs := 0
		rig.edit(func() {
			rig.fail = func(cameraEventsRequest) (string, error) {
				runs++
				switch {
				case runs > 5:
					return "", nil
				case runs%2 == 1:
					return "", errEventsRigPlugin
				default:
					return cameraEventsFailureEmit, nil
				}
			}
		})
		rig.say("alarm-on")
		rig.sleep(10 * time.Minute)
		require.Equal(t, []string{eventsCamA + ` alarm-on after ""`}, rig.tookEvents())
	}, eventsCamA)
}

func TestCameraEventsBatchCountsTheStatesSentWithIt(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		message := func(i int) string { return strconv.Itoa(i) + strings.Repeat("x", 60*1024) }
		rig.say(message(0), message(1))

		// Bytes of each run with several messages, without its last message.
		var before []int
		rig.edit(func() {
			rig.fail = func(request cameraEventsRequest) (string, error) {
				size, count := 0, 0
				for _, device := range request.Devices {
					size += len(device.State)
					for _, m := range device.Messages {
						size += len(m)
						count++
					}
				}
				if count > 1 {
					last := request.Devices[len(request.Devices)-1].Messages
					before = append(before, size-len(last[len(last)-1]))
				}
				return "", nil
			}
		})
		burst := make([]string, 8)
		for i := range burst {
			burst[i] = message(i + 2)
		}
		rig.say(burst...)
		require.Len(t, rig.tookEvents(), 10)
		var sizes []int
		rig.edit(func() { sizes = slices.Clone(before) })
		require.NotEmpty(t, sizes)
		for _, size := range sizes {
			require.Less(t, size, maxCameraEventsBatchBytes)
		}
	}, eventsCamA)
}

func TestCameraEventsRefusedSubscriptionEndsTheConnection(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		rig.edit(func() {
			rig.fail = func(cameraEventsRequest) (string, error) { return cameraEventsFailureUnsupported, nil }
		})
		rig.say("subscription refused")
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureUnsupported}, rig.disconnected())
		require.Zero(t, rig.openSockets(eventsCamA))
	}, eventsCamA)
}

func TestCameraEventsStayWithinTheConnectionLimit(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.manager.setLimits(pluginEngineLimits{MaxOpenConnections: 5})
		rig.manager.updateConfigStats(1, 1, 0, engineUsage{connections: 4})
		rig.assign("revision-1")
		require.Equal(t, 1, rig.engineConnections(), "what the checks asked for stays free")
		require.Len(t, rig.disconnected(), 1)
		require.Contains(t, []string{rig.disconnected()[eventsCamA], rig.disconnected()[eventsCamB]}, cameraEventsFailureConnectionLimit)
	}, eventsCamA, eventsCamB)
}

func TestCameraEventsAddressMustBePermitted(t *testing.T) {
	t.Parallel()
	const outside = "198.51.100.10"
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.assign("revision-1")
		require.Equal(t, map[string]string{outside: cameraEventsFailureNotPermitted}, rig.disconnected())
		require.Empty(t, rig.tookAttempts(outside))
	}, outside)
}

// A plugin from before live events has no such export.
func TestCameraEventsNeedAPluginThatKnowsThem(t *testing.T) {
	t.Parallel()
	manager, assignmentID := newCameraPTZTestPlugin(t, submitResultTestModule([]byte(`{"status":"OK"}`)))
	assignment, ok := manager.lookupRunnerAssignment(assignmentID)
	require.True(t, ok)

	listener := manager.newCameraEventListener(assignment)
	listener.serve(nil)
	require.Equal(t, cameraEventsStatus{
		Schema: cameraEventsStatusSchema, FailureClass: cameraEventsFailurePluginUpgrade,
	}, listener.status())
}

func TestCameraEventsRunsGetOnlyTheConfigTheyNeed(t *testing.T) {
	t.Parallel()
	params := []byte(`{"schema":"serviceradar.plugin_inputs.v1","template":{"username":"invented-user"},"inputs":[{"items":[]}]}`)
	for action, want := range map[string]string{
		cameraEventsActionPlan: `{"schema":"serviceradar.plugin_inputs.v1","template":{"username":"invented-user"},"inputs":[{"items":[]}],
			"_serviceradar_camera_events_request":{"schema":"serviceradar.camera_events_request.v1","action":"plan"}}`,
		cameraEventsActionConnect: `{"schema":"serviceradar.plugin_inputs.v1","template":{"username":"invented-user"},
			"_serviceradar_camera_events_request":{"schema":"serviceradar.camera_events_request.v1","action":"connect"}}`,
		cameraEventsActionEvents: `{"_serviceradar_camera_events_request":{"schema":"serviceradar.camera_events_request.v1","action":"events"}}`,
	} {
		got, err := buildCameraEventsConfig(params, cameraEventsRequest{Action: action})
		require.NoError(t, err)
		require.JSONEq(t, want, string(got))
	}
}

func TestCameraEventsStatusReachesTheScheduledRun(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.edit(func() { rig.devices[eventsCamB].unreachable = eventsRigRefuses })
		rig.assign("revision-1")
		exec := newPluginExecution(rig.manager, &pluginAssignment{AssignmentID: eventsRigAssignment, ParamsJSON: []byte(`{"host":"x"}`)})
		exec.addCameraEventsStatus()
		require.JSONEq(t, `{"host":"x","_serviceradar_camera_events_status":{
			"schema":"serviceradar.camera_events_status.v1","planned":true,"total":2,"connected":1,
			"devices":[{"id":"192.0.2.11","failure_class":"unreachable"}]}}`, string(exec.configJSON))

		other := newPluginExecution(rig.manager, &pluginAssignment{AssignmentID: "assignment-other", ParamsJSON: []byte(`{}`)})
		other.addCameraEventsStatus()
		require.JSONEq(t, `{}`, string(other.configJSON))
	}, eventsCamA, eventsCamB)
}

func TestCameraEventsTrustTheRootsOfPluginHTTP(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		serverTLS, roots := eventsRigCertificates(t, eventsCamA)
		rig.serverTLS = serverTLS
		rig.manager.httpClient = &http.Client{Transport: &http.Transport{
			TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots},
		}}
		rig.assign("revision-1")
		require.Empty(t, rig.disconnected())
		rig.say("alarm-on")
		require.Equal(t, []string{eventsCamA + ` alarm-on after ""`}, rig.tookEvents())
	}, eventsCamA)
}

func TestCameraEventsFailClosedWithoutTrustedRoots(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		serverTLS, _ := eventsRigCertificates(t, eventsCamA)
		rig.serverTLS = serverTLS
		rig.manager.httpClient = unavailablePluginHTTPClient(nil)
		rig.assign("revision-1")
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureNotPermitted}, rig.disconnected())

		rig.edit(func() { rig.insecure = true })
		rig.assign("revision-2")
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureNotPermitted}, rig.disconnected(),
			"skipping verification does not skip a trust configuration that failed")
		require.Empty(t, rig.tookAttempts(eventsCamA))
	}, eventsCamA)
}

func TestCameraEventsLostConnectionShowsWhileTheyCannotBeStored(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.edit(func() { rig.devices[eventsCamB].unreachable = eventsRigRefuses })
		rig.assign("revision-1")
		rig.edit(func() {
			rig.fail = func(cameraEventsRequest) (string, error) { return cameraEventsFailureEmit, nil }
		})
		rig.say("alarm-on")
		rig.tookAttempts(eventsCamA)
		rig.tookAttempts(eventsCamB)

		rig.drop()
		rig.sleep(5 * time.Minute)
		require.Equal(t, map[string]string{
			eventsCamA: cameraEventsFailureConnectionLost,
			eventsCamB: cameraEventsFailureUnreachable,
		}, rig.disconnected())
		require.Empty(t, rig.tookAttempts(eventsCamA), "it reconnects once the plugin has seen what was read")
		require.Greater(t, len(rig.tookAttempts(eventsCamB)), 4, "a device nothing was read from keeps trying")

		rig.edit(func() { rig.fail = nil })
		rig.sleep(2 * time.Minute)
		require.Equal(t, []string{eventsCamA + ` alarm-on after ""`}, rig.tookEvents())
		require.Equal(t, map[string]string{eventsCamB: cameraEventsFailureUnreachable}, rig.disconnected())
	}, eventsCamA, eventsCamB)
}

func TestCameraEventsFirstConnectionsStartAtOnce(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		rig.manager.cameraEvents.deps.spread = nil
		spread := rig.manager.newCameraEventListener(&pluginAssignment{AssignmentID: eventsRigAssignment}).deps.spread
		lowest := time.Second
		for range 1000 {
			delay := spread(time.Second)
			require.GreaterOrEqual(t, delay, time.Duration(0))
			require.LessOrEqual(t, delay, time.Second)
			lowest = min(lowest, delay)
		}
		require.Less(t, lowest, 100*time.Millisecond, "delays are drawn from zero up")

		var windows []time.Duration
		rig.manager.cameraEvents.deps.spread = func(window time.Duration) time.Duration {
			rig.edit(func() { windows = append(windows, window) })
			return 0
		}
		rig.assign("revision-1")
		require.Equal(t, []int{0, 0}, rig.tookAttempts(eventsCamA))
		rig.edit(func() {
			require.Equal(t, []time.Duration{20 * time.Millisecond, 20 * time.Millisecond}, windows,
				"10ms for each of the two devices")
		})
	}, eventsCamA, eventsCamB)
}

func TestCameraEventsEngineLimitAboveTheDefaultCap(t *testing.T) {
	t.Parallel()
	inEventsRig(t, func(rig *eventsRig) {
		t := rig.t // of the bubble
		// Listeners of other assignments already hold this many.
		rig.manager.cameraEvents.open = maxCameraEventListeners
		rig.assign("revision-1")
		require.Equal(t, map[string]string{eventsCamA: cameraEventsFailureConnectionLimit}, rig.disconnected(),
			"without an engine limit 2048 is the cap")

		rig.assign("")
		rig.manager.setLimits(pluginEngineLimits{MaxOpenConnections: 2 * maxCameraEventListeners})
		rig.assign("revision-2")
		require.Empty(t, rig.disconnected(), "an engine limit replaces the cap")
	}, eventsCamA)
}
