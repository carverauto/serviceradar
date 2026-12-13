/*
 * Copyright 2026 Carver Automation Corporation.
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
	"os"
	"path/filepath"
	"reflect"
	"testing"

	agentaddon "github.com/carverauto/serviceradar/go/pkg/agent/addon"
)

const testResourceDropIn = "50-serviceradar-resources.conf"

// systemd applies CPUQuota= and MemoryMax= to the unit that runs the processes
// and ignores a [Service] section on a timer, so a timer add-on's limits belong
// to the service the timer starts. An agent-updater that wrote them to the timer
// leaves a drop-in there, which the next install removes.
func TestTimerResourceLimitsApplyToTheServiceItStarts(t *testing.T) {
	const timer, service = "serviceradar-ref.timer", "serviceradar-ref-run.service"
	fixture := newDeviceInstallFixture(t)
	fixture.resources = agentaddon.Resources{
		CPUMaxPercent:   50,
		MemoryMaxBytes:  268435456,
		MemoryHighBytes: 201326592,
		TasksMax:        32,
		Slice:           "serviceradar-addons.slice",
	}
	timerDropIns := filepath.Join(fixture.unitDir, timer+".d")
	if err := os.MkdirAll(timerDropIns, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(timerDropIns, testResourceDropIn), []byte("[Service]\nMemoryMax=1\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	units := map[string][]byte{
		timer:   []byte("[Timer]\nOnCalendar=hourly\nUnit=" + service + "\n"),
		service: []byte("[Service]\nType=oneshot\nExecStart=/bin/true\n"),
	}
	if err := fixture.installBundle(t, "1.0.0", units, timer, nil); err != nil {
		t.Fatalf("install: %v", err)
	}

	want := map[string][]string{
		"CPUQuota":   {"50%"},
		"MemoryMax":  {"268435456"},
		"MemoryHigh": {"201326592"},
		"TasksMax":   {"32"},
		"Slice":      {"serviceradar-addons.slice"},
	}
	if got := fixture.dropInDirectives(t, service, testResourceDropIn); !reflect.DeepEqual(got, want) {
		t.Fatalf("service limits = %v, want %v", got, want)
	}
	if got := fixture.dropInDirectives(t, timer, testResourceDropIn); got != nil {
		t.Fatalf("timer kept a resource drop-in: %v", got)
	}
}

// A version that stops declaring limits runs without the former ones.
func TestResourceLimitsAreWithdrawnWithTheManifest(t *testing.T) {
	fixture := newDeviceInstallFixture(t)
	fixture.resources = agentaddon.Resources{TasksMax: 32}
	if err := fixture.install(t, "1.0.0"); err != nil {
		t.Fatalf("install 1.0.0: %v", err)
	}
	want := map[string][]string{"TasksMax": {"32"}}
	if got := fixture.dropInDirectives(t, testDeviceUnit, testResourceDropIn); !reflect.DeepEqual(got, want) {
		t.Fatalf("service limits = %v, want %v", got, want)
	}

	fixture.resources = agentaddon.Resources{}
	if err := fixture.install(t, "2.0.0"); err != nil {
		t.Fatalf("install 2.0.0: %v", err)
	}
	if got := fixture.dropInDirectives(t, testDeviceUnit, testResourceDropIn); got != nil {
		t.Fatalf("limits survived their withdrawal: %v", got)
	}
}
