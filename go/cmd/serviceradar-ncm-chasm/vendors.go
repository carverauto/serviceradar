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
	"fmt"
	"regexp"
	"strings"
)

type vendorProfile struct {
	Name              string
	DisablePage       string
	ShowRunning       string
	ShowStartup       string
	EnterConfig       string
	ExitConfig        []string
	PromptRegex       string
	ConfigPromptRegex string
	ErrorRegex        string
}

const commonCLIErrorRegex = `(?im)^\s*(?:%\s*(?:Invalid|Incomplete|Ambiguous|Authorization|Unrecognized|Error|Bad)|syntax error|unknown command|bad command name|expected end of command|configuration failed|commit failed|error:\s+)`

var vendorProfiles = map[string]vendorProfile{
	"cisco_ios": {
		Name:              "cisco-ios-backup",
		DisablePage:       "terminal length 0",
		ShowRunning:       "show running-config",
		ShowStartup:       "show startup-config",
		EnterConfig:       "configure terminal",
		ExitConfig:        []string{"end"},
		PromptRegex:       `[>#]\s*$`,
		ConfigPromptRegex: `\(config[^)]*\)#\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
	"cisco_nxos": {
		Name:              "cisco-nxos-backup",
		DisablePage:       "terminal length 0",
		ShowRunning:       "show running-config",
		ShowStartup:       "show startup-config",
		EnterConfig:       "configure terminal",
		ExitConfig:        []string{"end"},
		PromptRegex:       `[>#]\s*$`,
		ConfigPromptRegex: `\(config[^)]*\)#\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
	"cisco_iosxr": {
		Name:              "cisco-iosxr-backup",
		DisablePage:       "terminal length 0",
		ShowRunning:       "show running-config",
		ShowStartup:       "show running-config",
		EnterConfig:       "configure terminal",
		ExitConfig:        []string{"commit", "end"},
		PromptRegex:       `[>#]\s*$`,
		ConfigPromptRegex: `\(config[^)]*\)#\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
	"arista_eos": {
		Name:              "arista-eos-backup",
		DisablePage:       "terminal length 0",
		ShowRunning:       "show running-config",
		ShowStartup:       "show startup-config",
		EnterConfig:       "configure terminal",
		ExitConfig:        []string{"end"},
		PromptRegex:       `[>#]\s*$`,
		ConfigPromptRegex: `\(config[^)]*\)#\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
	"juniper_junos": {
		Name:              "juniper-junos-backup",
		DisablePage:       "set cli screen-length 0",
		ShowRunning:       "show configuration | no-more",
		ShowStartup:       "show configuration | no-more",
		EnterConfig:       "configure",
		ExitConfig:        []string{"commit and-quit"},
		PromptRegex:       `[>#%]\s*$`,
		ConfigPromptRegex: `#\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
	"vyos": {
		Name:              "vyos-backup",
		DisablePage:       "terminal length 0",
		ShowRunning:       "show configuration commands | no-more",
		ShowStartup:       "show configuration commands | no-more",
		EnterConfig:       "configure",
		ExitConfig:        []string{"commit", "save", "exit"},
		PromptRegex:       `[$#]\s*$`,
		ConfigPromptRegex: `#\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
	"mikrotik_routeros": {
		Name:              "mikrotik-routeros-backup",
		DisablePage:       "",
		ShowRunning:       "/export show-sensitive",
		ShowStartup:       "/export show-sensitive",
		EnterConfig:       "",
		ExitConfig:        nil,
		PromptRegex:       `\]\s*>\s*$`,
		ConfigPromptRegex: `\]\s*>\s*$`,
		ErrorRegex:        commonCLIErrorRegex,
	},
}

func lookupVendorProfile(vendorSyntax string) (vendorProfile, error) {
	key := strings.ToLower(strings.TrimSpace(vendorSyntax))
	p, ok := vendorProfiles[key]
	if !ok {
		return vendorProfile{}, fmt.Errorf("unsupported_vendor_syntax: %s", vendorSyntax)
	}
	return p, nil
}

func showCommandFor(p vendorProfile, configKind string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(configKind)) {
	case "running":
		return p.ShowRunning, nil
	case "startup":
		return p.ShowStartup, nil
	default:
		return "", fmt.Errorf("unsupported_config_kind: %s", configKind)
	}
}

func builtinVendorFSM(vendorSyntax, configKind string) (string, error) {
	p, err := lookupVendorProfile(vendorSyntax)
	if err != nil {
		return "", err
	}
	showCmd, err := showCommandFor(p, configKind)
	if err != nil {
		return "", err
	}

	seqCases := []map[string]any{}
	if p.DisablePage != "" {
		seqCases = append(seqCases, map[string]any{
			"regexp": p.PromptRegex,
			"send":   p.DisablePage + "\n",
		})
	}
	seqCases = append(seqCases, map[string]any{
		"regexp": p.PromptRegex,
		"send":   showCmd + "\n",
		"goto":   "Capture",
	})

	startMode := "C_SEQUENCE"
	if len(seqCases) < 2 {
		startMode = "C_ANY"
	}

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
				"mode":       startMode,
				"case":       seqCases,
			},
			{
				"name": "Capture",
				"mode": "C_ANY",
				"case": []map[string]any{
					{
						"regexp":         p.ErrorRegex,
						"result":         "R_FAILURE",
						"result_message": "device reported CLI error during backup",
						"goto":           "End",
					},
					{
						"regexp":         p.PromptRegex,
						"result":         "R_SUCCESS",
						"result_message": "backup captured",
						"goto":           "End",
					},
				},
			},
		},
	}

	encoded, err := json.Marshal(def)
	if err != nil {
		return "", err
	}
	return string(encoded), nil
}

func detectCLIError(output string, p vendorProfile) string {
	re, err := regexp.Compile(p.ErrorRegex)
	if err != nil {
		return ""
	}
	loc := re.FindStringIndex(output)
	if loc == nil {
		return ""
	}
	lineStart := strings.LastIndex(output[:loc[0]], "\n") + 1
	lineEnd := strings.Index(output[loc[0]:], "\n")
	if lineEnd < 0 {
		return strings.TrimSpace(output[lineStart:])
	}
	return strings.TrimSpace(output[lineStart : loc[0]+lineEnd])
}
