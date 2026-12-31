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
	"encoding/json"
	"strings"
)

type vendorProfile struct {
	Name        string
	DisablePage string
	ShowRunning string
	ShowStartup string
	PromptRegex string
}

var vendorProfiles = map[string]vendorProfile{
	"cisco_ios": {
		Name:        "cisco-ios-backup",
		DisablePage: "terminal length 0",
		ShowRunning: "show running-config",
		ShowStartup: "show startup-config",
		PromptRegex: `[>#]\s*$`,
	},
	"cisco_nxos": {
		Name:        "cisco-nxos-backup",
		DisablePage: "terminal length 0",
		ShowRunning: "show running-config",
		ShowStartup: "show startup-config",
		PromptRegex: `[>#]\s*$`,
	},
	"cisco_iosxr": {
		Name:        "cisco-iosxr-backup",
		DisablePage: "terminal length 0",
		ShowRunning: "show running-config",
		ShowStartup: "show running-config",
		PromptRegex: `[>#]\s*$`,
	},
	"arista_eos": {
		Name:        "arista-eos-backup",
		DisablePage: "terminal length 0",
		ShowRunning: "show running-config",
		ShowStartup: "show startup-config",
		PromptRegex: `[>#]\s*$`,
	},
	"juniper_junos": {
		Name:        "juniper-junos-backup",
		DisablePage: "set cli screen-length 0",
		ShowRunning: "show configuration | no-more",
		ShowStartup: "show configuration | no-more",
		PromptRegex: `[>#%]\s*$`,
	},
	"vyos": {
		Name:        "vyos-backup",
		DisablePage: "terminal length 0",
		ShowRunning: "show configuration commands | no-more",
		ShowStartup: "show configuration commands | no-more",
		PromptRegex: `[$#]\s*$`,
	},
	"mikrotik_routeros": {
		Name:        "mikrotik-routeros-backup",
		DisablePage: "",
		ShowRunning: "/export show-sensitive",
		ShowStartup: "/export show-sensitive",
		PromptRegex: `\]\s*>\s*$`,
	},
	"nokia_srl": {
		Name:        "nokia-srl-backup",
		DisablePage: "environment more false",
		ShowRunning: "info flat",
		ShowStartup: "info flat",
		PromptRegex: `[>#]\s*$`,
	},
}

func builtinVendorFSM(vendorSyntax, configKind string) string {
	key := strings.ToLower(strings.TrimSpace(vendorSyntax))
	p, ok := vendorProfiles[key]
	if !ok {
		p = vendorProfiles["cisco_ios"]
	}

	showCmd := p.ShowRunning
	if strings.EqualFold(configKind, "startup") && p.ShowStartup != "" {
		showCmd = p.ShowStartup
	}

	seqCases := []map[string]any{}
	if p.DisablePage != "" {
		seqCases = append(seqCases, map[string]any{
			"regexp": p.PromptRegex,
			"send":   p.DisablePage + "\n",
		})
	}
	seqCases = append(seqCases,
		map[string]any{
			"regexp": p.PromptRegex,
			"send":   showCmd + "\n",
		},
		map[string]any{
			"regexp":         p.PromptRegex,
			"result":         "R_SUCCESS",
			"result_message": "backup captured",
			"goto":           "End",
		},
	)

	def := map[string]any{
		"name":        p.Name,
		"description": "Built-in read-only configuration backup FSM",
		"parameters": map[string]any{
			"default_timeout_ms": 30000,
			"global_timeout_ms":  60000,
		},
		"state": []map[string]any{
			{
				"name":       "Start",
				"send_first": "\n",
				"mode":       "C_SEQUENCE",
				"case":       seqCases,
			},
		},
	}

	encoded, _ := json.Marshal(def)
	return string(encoded)
}
