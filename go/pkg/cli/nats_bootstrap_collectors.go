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
	"fmt"
	"os"
	"path/filepath"

	"github.com/carverauto/serviceradar/go/pkg/nats/accounts"
)

// Each collector gets a separate identity in the platform account. The
// platform user cannot publish collector-normalized syslog or SNMP traps.
func writeCollectorCredentials(account, seed string, paths *natsBootstrapPaths) error {
	for _, service := range []struct {
		name   string
		target *string
		issue  func(string, string) (*accounts.UserCredentials, error)
	}{
		{"flow-collector", &paths.flowCollectorCredsPath, generateFlowCollectorCreds},
		{"log-collector", &paths.logCollectorCredsPath, generateLogCollectorCreds},
		{"trapd", &paths.trapdCredsPath, generateTrapdCreds},
	} {
		credentials, err := service.issue(account, seed)
		if err != nil {
			return fmt.Errorf("issue %s credentials: %w", service.name, err)
		}
		path := filepath.Join(paths.outputDir, service.name+".creds")
		if err := os.WriteFile(path, []byte(credentials.CredsFileContent), 0600); err != nil {
			return fmt.Errorf("write %s credentials: %w", service.name, err)
		}
		*service.target = path
	}
	return nil
}

// Bucket readers need a direct lookup, an ordered consumer and flow control.
func readCollectorBucket(stream string) []string {
	return []string{
		"$JS.API.STREAM.INFO." + stream,
		"$JS.API.DIRECT.GET." + stream + ".>",
		"$JS.API.CONSUMER.CREATE." + stream,
		"$JS.API.CONSUMER.CREATE." + stream + ".>",
		"$JS.API.CONSUMER.DELETE." + stream + ".>",
		"$JS.FC." + stream + ".>",
	}
}

func generateLogCollectorCreds(account, seed string) (*accounts.UserCredentials, error) {
	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{
			"logs.normalized.syslog", "logs.otel", "otel.>",
			"rum.beacons.>", "metrics.rum.>", "config.rum.policy.snapshot",
			"$JS.API.STREAM.INFO.events", "$JS.API.STREAM.CREATE.events", "$JS.API.STREAM.UPDATE.events",
		}, readCollectorBucket("KV_serviceradar-zen-rules")...),
		SubscribeAllow: []string{"_INBOX.>", "config.rum.policy.updates"},
	}
	return accounts.GenerateUserCredentials(account, seed, "log-collector", accounts.CredentialTypeService, permissions, 0)
}

func generateTrapdCreds(account, seed string) (*accounts.UserCredentials, error) {
	// Core creates SNMP_TRAPS. The receiver only publishes its own batches
	// and metrics and reads MIBs from the two operator-managed buckets.
	allow := []string{"traps.snmp.v1.default.*", "metrics.trapd.*", "$JS.API.STREAM.MSG.GET.OBJ_serviceradar-snmp-mibs-operator"}
	for _, stream := range []string{"KV_serviceradar-snmp-mibs", "OBJ_serviceradar-snmp-mibs-operator"} {
		allow = append(allow, readCollectorBucket(stream)...)
	}
	permissions := &accounts.UserPermissions{PublishAllow: allow, SubscribeAllow: []string{"_INBOX.>"}}
	return accounts.GenerateUserCredentials(account, seed, "trapd", accounts.CredentialTypeService, permissions, 0)
}
