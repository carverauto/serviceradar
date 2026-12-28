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

package cli

import (
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func TestBootstrapCollectorCredentials(t *testing.T) {
	paths := &natsBootstrapPaths{outputDir: t.TempDir()}
	if err := writeCollectorCredentials("platform", bootstrapTestAccount(t), paths); err != nil {
		t.Fatal(err)
	}
	for _, tt := range []struct {
		name, path string
		required   []string
	}{
		{"flow-collector", paths.flowCollectorCredsPath, []string{"flows.raw.>"}},
		{"log-collector", paths.logCollectorCredsPath, []string{"logs.normalized.syslog", "logs.otel", "$JS.API.STREAM.INFO.events", "$JS.API.STREAM.CREATE.events", "$JS.API.STREAM.UPDATE.events", "$JS.API.STREAM.INFO.KV_serviceradar-zen-rules"}},
		{"trapd", paths.trapdCredsPath, []string{"traps.snmp.v1.default.*", "metrics.trapd.*", "$JS.API.STREAM.INFO.KV_serviceradar-snmp-mibs"}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if tt.path != filepath.Join(paths.outputDir, tt.name+".creds") {
				t.Fatalf("wrong path %q", tt.path)
			}
			data, err := os.ReadFile(tt.path)
			if err != nil {
				t.Fatal(err)
			}
			claims := decodeUserClaims(t, string(data))
			for _, subj := range tt.required {
				if !slices.Contains(claims.Pub.Allow, subj) {
					t.Errorf("missing %s in %v", subj, claims.Pub.Allow)
				}
			}
			for _, subj := range []string{">", "logs.>", "logs.normalized.>", "logs.syslog", "logs.snmp", "$JS.API.>", "$JS.API.STREAM.CREATE.SNMP_TRAPS", "traps.snmp.v1.>"} {
				if slices.Contains(claims.Pub.Allow, subj) {
					t.Errorf("unexpected grant %s", subj)
				}
			}
			if !slices.Contains(claims.Sub.Allow, "_INBOX.>") {
				t.Error("cannot receive acknowledgments")
			}
			if (tt.name == "trapd") != slices.Contains(claims.Pub.Allow, "traps.snmp.v1.default.*") ||
				(tt.name == "log-collector") != slices.Contains(claims.Pub.Allow, "logs.normalized.syslog") {
				t.Error("collector subjects are not scoped by producer")
			}
		})
	}
}
