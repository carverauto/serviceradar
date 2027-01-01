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

package main

import (
	"fmt"
	"net"
	"strconv"
	"strings"
)

type runtimePaths struct {
	ConfigPath       string
	CredsPath        string
	LocalAuthFile    string
	LocalCAFile      string
	LocalCertFile    string
	LocalKeyFile     string
	UpstreamCAFile   string
	UpstreamCertFile string
	UpstreamKeyFile  string
}

func renderConfig(cfg *Config, rt *runtimePaths) string {
	var b strings.Builder
	b.WriteString("# Rendered by serviceradar-nats-leaf-addon. Do not edit by hand.\n")
	fmt.Fprintf(&b, "server_name: %s\n", strconv.Quote(cfg.ServerName))
	fmt.Fprintf(&b, "debug: %t\n", cfg.Debug)
	fmt.Fprintf(&b, "listen: %s\n", strconv.Quote(cfg.LocalListen))
	fmt.Fprintf(&b, "http: %s\n", strconv.Quote(cfg.MonitorListen))
	fmt.Fprintf(&b, "lame_duck_duration: %s\n", strconv.Quote(cfg.LameDuckDuration))
	fmt.Fprintf(&b, "lame_duck_grace_period: %s\n", strconv.Quote(cfg.LameDuckGracePeriod))

	if cfg.LocalTLS != nil {
		b.WriteString("\ntls {\n")
		if rt.LocalCertFile != "" {
			fmt.Fprintf(&b, "  cert_file: %s\n", strconv.Quote(rt.LocalCertFile))
		}
		if rt.LocalKeyFile != "" {
			fmt.Fprintf(&b, "  key_file: %s\n", strconv.Quote(rt.LocalKeyFile))
		}
		if rt.LocalCAFile != "" {
			fmt.Fprintf(&b, "  ca_file: %s\n", strconv.Quote(rt.LocalCAFile))
		}
		if cfg.verifyAndMapEnabled() {
			b.WriteString("  verify_and_map: true\n")
		} else {
			b.WriteString("  verify: true\n")
		}
		b.WriteString("}\n")
	}

	if includePath := rt.LocalAuthFile; includePath != "" {
		// nats-server resolves include paths relative to the config file directory
		// via filepath.Join(p.fp, it.val), even for absolute paths; buildRuntimePlan
		// stages local-auth.conf beside nats-leaf.conf and sets rt.LocalAuthFile.
		fmt.Fprintf(&b, "\ninclude %s\n", strconv.Quote(includePath))
	} else if cfg.LocalAuthFile != "" {
		fmt.Fprintf(&b, "\ninclude %s\n", strconv.Quote(cfg.LocalAuthFile))
	}

	if len(cfg.DirectLeafIdentities) > 0 {
		writeDirectLeafAuthorization(&b, cfg.DirectLeafIdentities)
	}

	b.WriteString("\njetstream {\n")
	fmt.Fprintf(&b, "  store_dir: %s\n", strconv.Quote(cfg.StoreDir))
	fmt.Fprintf(&b, "  max_memory_store: %d\n", cfg.JetStreamMaxMemory.Bytes)
	fmt.Fprintf(&b, "  max_file_store: %d\n", cfg.JetStreamMaxFile.Bytes)
	fmt.Fprintf(&b, "  domain: %s\n", strconv.Quote(cfg.JetStreamDomain))
	b.WriteString("}\n")

	if cfg.MQTT != nil && cfg.MQTT.Enabled {
		writeMQTTBlock(&b, cfg.MQTT, rt)
	}

	b.WriteString("\nleafnodes {\n")
	b.WriteString("  remotes = [\n")
	b.WriteString("    {\n")
	fmt.Fprintf(&b, "      url: %s\n", strconv.Quote(cfg.UpstreamURL))
	if cfg.Account != "" {
		fmt.Fprintf(&b, "      account: %s\n", strconv.Quote(cfg.Account))
	}
	if rt.CredsPath != "" {
		fmt.Fprintf(&b, "      credentials: %s\n", strconv.Quote(rt.CredsPath))
	}
	if len(cfg.DenyExports) > 0 {
		fmt.Fprintf(&b, "      deny_exports: %s\n", formatStringArray(cfg.DenyExports))
	}
	if cfg.UpstreamTLS != nil {
		b.WriteString("      tls {\n")
		if rt.UpstreamCertFile != "" {
			fmt.Fprintf(&b, "        cert_file: %s\n", strconv.Quote(rt.UpstreamCertFile))
		}
		if rt.UpstreamKeyFile != "" {
			fmt.Fprintf(&b, "        key_file: %s\n", strconv.Quote(rt.UpstreamKeyFile))
		}
		if rt.UpstreamCAFile != "" {
			fmt.Fprintf(&b, "        ca_file: %s\n", strconv.Quote(rt.UpstreamCAFile))
		}
		if cfg.hybridKexEnabled() {
			b.WriteString("        min_version: \"1.3\"\n")
			b.WriteString("        curve_preferences: [\"X25519MLKEM768\"]\n")
		}
		b.WriteString("      }\n")
	}
	b.WriteString("    }\n")
	b.WriteString("  ]\n")
	b.WriteString("}\n")

	return b.String()
}

func writeDirectLeafAuthorization(b *strings.Builder, identities []DirectLeafIdentity) {
	b.WriteString("\nauthorization {\n")
	b.WriteString("  default_permissions: {\n")
	b.WriteString("    publish: {\n")
	b.WriteString("      allow: [\"logs.>\", \"logs.otel\", \"otel.traces.>\", \"otel.metrics.>\", \"events.netflow.>\", \"events.falco.>\", \"netflow.>\", \"flow.host-slice.>\", \"flow.raw.>\", \"$JS.API.>\", \"$JS.ACK.>\", \"_INBOX.>\"]\n")
	b.WriteString("      deny: [\"$SYS.>\"]\n")
	b.WriteString("    }\n")
	b.WriteString("    subscribe: {\n")
	b.WriteString("      allow: [\"$JS.API.>\", \"$JS.ACK.>\", \"_INBOX.>\"]\n")
	b.WriteString("      deny: [\"$SYS.>\"]\n")
	b.WriteString("    }\n")
	b.WriteString("  }\n")
	b.WriteString("  users: [\n")
	for i, id := range identities {
		cn := fmt.Sprintf("CN=%s.%s.serviceradar", id.ComponentID, id.PartitionID)
		b.WriteString("    {\n")
		fmt.Fprintf(b, "      user: %s\n", strconv.Quote(cn))
		b.WriteString("      permissions: {\n")
		b.WriteString("        publish: {\n")
		fmt.Fprintf(b, "          allow: %s\n", formatStringArray(id.Scope.Publish))
		b.WriteString("          deny: [\"$SYS.>\", \"_INBOX.>\"]\n")
		b.WriteString("        }\n")
		b.WriteString("        subscribe: {\n")
		fmt.Fprintf(b, "          allow: %s\n", formatStringArray(id.Scope.Subscribe))
		b.WriteString("          deny: [\"$SYS.>\"]\n")
		b.WriteString("        }\n")
		b.WriteString("      }\n")
		if i < len(identities)-1 {
			b.WriteString("    },\n")
		} else {
			b.WriteString("    }\n")
		}
	}
	b.WriteString("  ]\n")
	b.WriteString("}\n")
}

func writeMQTTBlock(b *strings.Builder, mqtt *MQTTConfig, rt *runtimePaths) {
	b.WriteString("\nmqtt {\n")
	fmt.Fprintf(b, "  port: %d\n", mqtt.Port)
	if mqtt.tlsEnabled() {
		certFile := mqtt.CertFile
		if certFile == "" {
			certFile = rt.LocalCertFile
		}
		keyFile := mqtt.KeyFile
		if keyFile == "" {
			keyFile = rt.LocalKeyFile
		}
		caFile := mqtt.CAFile
		if caFile == "" {
			caFile = rt.LocalCAFile
		}
		b.WriteString("  tls {\n")
		if certFile != "" {
			fmt.Fprintf(b, "    cert_file: %s\n", strconv.Quote(certFile))
		}
		if keyFile != "" {
			fmt.Fprintf(b, "    key_file: %s\n", strconv.Quote(keyFile))
		}
		if caFile != "" {
			fmt.Fprintf(b, "    ca_file: %s\n", strconv.Quote(caFile))
		}
		b.WriteString("    verify: true\n")
		b.WriteString("    verify_and_map: true\n")
		b.WriteString("  }\n")
	}
	b.WriteString("}\n")
}

func formatStringArray(items []string) string {
	quoted := make([]string, len(items))
	for i, item := range items {
		quoted[i] = strconv.Quote(item)
	}
	return "[" + strings.Join(quoted, ", ") + "]"
}

func monitorProbeBaseURL(monitorListen string) string {
	host, port, err := net.SplitHostPort(monitorListen)
	if err != nil {
		return "http://" + monitorListen
	}
	switch host {
	case "0.0.0.0":
		host = "127.0.0.1"
	case "::":
		host = "::1"
	}
	return "http://" + net.JoinHostPort(host, port)
}
