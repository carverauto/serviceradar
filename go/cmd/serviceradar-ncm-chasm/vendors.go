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
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/google/chasm/go/chasm"
)

var (
	errUnsupportedVendorSyntax        = errors.New("unsupported_vendor_syntax")
	errUnsupportedConfigKindForVendor = errors.New("unsupported_config_kind_for_vendor")
	errUnsupportedConfigKind          = errors.New("unsupported_config_kind")
	errRestoreRequiresStagedReplace   = errors.New("restore_requires_staged_replace")
	errUnsupportedRestoreVendor       = errors.New("unsupported_restore_vendor")
)

const (
	vendorJunos                  = "juniper_junos"
	vendorRouterOS               = "mikrotik_routeros"
	vendorVyOS                   = "vyos"
	restoreModeInlineOverride    = "inline_override"
	restoreModeStagedFileReplace = "staged_file_replace"
	restoreModeUnsupported       = "unsupported"
)

//go:embed vendors.json
var embeddedVendorsJSON []byte

type vendorCatalogFile struct {
	CLIErrorRegex string                   `json:"cli_error_regex"`
	Vendors       map[string]vendorProfile `json:"vendors"`
}

type vendorProfile struct {
	errorRE           *regexp.Regexp
	promptRE          *regexp.Regexp
	cfgPromptRE       *regexp.Regexp
	ExitConfig        []string `json:"exit_config"`
	Name              string   `json:"name"`
	DisablePage       string   `json:"disable_page"`
	ShowRunning       string   `json:"show_running"`
	ShowStartup       string   `json:"show_startup"`
	RestoreMode       string   `json:"restore_mode"`
	EnterConfig       string   `json:"enter_config"`
	PromptRegex       string   `json:"prompt_regex"`
	ConfigPromptRegex string   `json:"config_prompt_regex"`
	ErrorRegex        string   `json:"error_regex,omitempty"`
	SupportsStartup   bool     `json:"supports_startup"`
}

type sessionPrompts struct {
	opRegex  string
	cfgRegex string
}

var loadVendorCatalog = sync.OnceValue(func() map[string]vendorProfile {
	var catalog vendorCatalogFile
	if err := json.Unmarshal(embeddedVendorsJSON, &catalog); err != nil {
		panic(fmt.Sprintf("invalid embedded vendors.json: %v", err))
	}
	for k, v := range catalog.Vendors {
		if v.ErrorRegex == "" {
			v.ErrorRegex = catalog.CLIErrorRegex
		}
		if v.ErrorRegex != "" {
			v.errorRE = regexp.MustCompile(v.ErrorRegex)
		}
		if v.PromptRegex != "" {
			v.promptRE = regexp.MustCompile(v.PromptRegex)
		}
		if v.ConfigPromptRegex != "" {
			v.cfgPromptRE = regexp.MustCompile(v.ConfigPromptRegex)
		}
		catalog.Vendors[k] = v
	}
	return catalog.Vendors
})

func vendorProfiles() map[string]vendorProfile {
	return loadVendorCatalog()
}

func lookupVendorProfile(vendorSyntax string) (vendorProfile, error) {
	key := strings.ToLower(strings.TrimSpace(vendorSyntax))
	p, ok := vendorProfiles()[key]
	if !ok {
		return vendorProfile{}, fmt.Errorf("%w: %s", errUnsupportedVendorSyntax, vendorSyntax)
	}
	return p, nil
}

func showCommandFor(vendorSyntax string, p vendorProfile, configKind string) (string, error) {
	key := strings.ToLower(strings.TrimSpace(vendorSyntax))
	switch strings.ToLower(strings.TrimSpace(configKind)) {
	case "running":
		return p.ShowRunning, nil
	case "startup":
		if !p.SupportsStartup || p.ShowStartup == "" {
			return "", fmt.Errorf("%w: %s:startup", errUnsupportedConfigKindForVendor, key)
		}
		return p.ShowStartup, nil
	default:
		return "", fmt.Errorf("%w: %s", errUnsupportedConfigKind, configKind)
	}
}

func validateRestoreSupport(vendorSyntax string, p vendorProfile) error {
	key := strings.ToLower(strings.TrimSpace(vendorSyntax))
	switch p.RestoreMode {
	case restoreModeInlineOverride:
		return nil
	case restoreModeStagedFileReplace:
		return fmt.Errorf("%w: %s", errRestoreRequiresStagedReplace, key)
	default:
		return fmt.Errorf("%w: %s", errUnsupportedRestoreVendor, key)
	}
}

func promptCaptureRegexForVendor(vendorSyntax string, p vendorProfile) (string, error) {
	switch strings.ToLower(strings.TrimSpace(vendorSyntax)) {
	case vendorRouterOS:
		return `(?m)^[ \t]*(?P<ObservedPrompt>\[[^\]]+\]\s*>)[ \t]*\r?$`, nil
	case vendorJunos:
		return `(?m)^[ \t]*(?P<ObservedPrompt>[^\s\r\n>#%]+[>#%])[ \t]*\r?$`, nil
	case vendorVyOS:
		return `(?m)^[ \t]*(?P<ObservedPrompt>[^\s\r\n$#]+[$#])[ \t]*\r?$`, nil
	default:
		tail := p.PromptRegex
		if tail == "" {
			tail = `[>#]\s*$`
		}
		tail = strings.TrimSuffix(tail, `\s*$`)
		return `(?m)^[ \t]*(?P<ObservedPrompt>[^\s\r\n>#]+` + tail + `)[ \t]*\r?$`, nil
	}
}

func deriveSessionPrompts(vendorSyntax string, p vendorProfile, observedPrompt string) sessionPrompts {
	trimmed := strings.TrimSpace(observedPrompt)
	if trimmed == "" {
		return sessionPrompts{opRegex: p.PromptRegex, cfgRegex: p.ConfigPromptRegex}
	}

	key := strings.ToLower(strings.TrimSpace(vendorSyntax))
	switch key {
	case vendorRouterOS:
		anchored := `(?m)^` + regexp.QuoteMeta(trimmed) + `\s*$`
		return sessionPrompts{opRegex: anchored, cfgRegex: anchored}
	case vendorJunos:
		prefix := strings.TrimRight(trimmed, ">#%")
		if prefix == "" {
			return sessionPrompts{opRegex: p.PromptRegex, cfgRegex: p.ConfigPromptRegex}
		}
		q := regexp.QuoteMeta(prefix)
		return sessionPrompts{
			opRegex:  `(?m)^` + q + `[>#%]\s*$`,
			cfgRegex: `(?m)^` + q + `#\s*$`,
		}
	case vendorVyOS:
		prefix := strings.TrimRight(trimmed, "$#")
		if prefix == "" {
			return sessionPrompts{opRegex: p.PromptRegex, cfgRegex: p.ConfigPromptRegex}
		}
		q := regexp.QuoteMeta(prefix)
		return sessionPrompts{
			opRegex:  `(?m)^` + q + `[$#]\s*$`,
			cfgRegex: `(?m)^` + q + `#\s*$`,
		}
	default:
		prefix := strings.TrimRight(trimmed, ">#")
		if prefix == "" {
			return sessionPrompts{opRegex: p.PromptRegex, cfgRegex: p.ConfigPromptRegex}
		}
		q := regexp.QuoteMeta(prefix)
		return sessionPrompts{
			opRegex:  `(?m)^` + q + `[>#]\s*$`,
			cfgRegex: `(?m)^` + q + `\(config[^)]*\)#\s*$`,
		}
	}
}

func mutationSessionPrompts(vendorSyntax string, p vendorProfile) sessionPrompts {
	switch strings.ToLower(strings.TrimSpace(vendorSyntax)) {
	case vendorRouterOS:
		const routerosPrompt = `(?m)^\[[^\]]+\]\s*>\s*$`
		return sessionPrompts{opRegex: routerosPrompt, cfgRegex: routerosPrompt}
	case vendorJunos:
		return sessionPrompts{
			opRegex:  `(?m)^[^\s>#%]+[>#%]\s*$`,
			cfgRegex: `(?m)^[^\s#]+#\s*$`,
		}
	case vendorVyOS:
		return sessionPrompts{
			opRegex:  `(?m)^[^\s$#]+[$#]\s*$`,
			cfgRegex: `(?m)^[^\s#]+#\s*$`,
		}
	default:
		if p.PromptRegex == "" || p.ConfigPromptRegex == "" {
			return sessionPrompts{opRegex: p.PromptRegex, cfgRegex: p.ConfigPromptRegex}
		}
		return sessionPrompts{
			opRegex:  `(?m)^[^\s>#()]+[>#]\s*$`,
			cfgRegex: `(?m)^[^\s>#()]+\(config[^)]*\)#\s*$`,
		}
	}
}

func builtinVendorFSMWithPrompt(vendorSyntax string, p vendorProfile, configKind, promptRegex string, timeoutSeconds int) (string, error) {
	showCmd, err := showCommandFor(vendorSyntax, p, configKind)
	if err != nil {
		return "", err
	}
	if promptRegex == "" {
		promptRegex = p.PromptRegex
	}
	if timeoutSeconds <= 0 {
		timeoutSeconds = 60
	}
	globalMs := timeoutSeconds * 1000
	defaultMs := globalMs / 2
	if defaultMs <= 0 {
		defaultMs = 500
	}
	if defaultMs >= globalMs {
		globalMs = defaultMs + 1000
	}

	seqCases := []map[string]any{}
	if p.DisablePage != "" {
		seqCases = append(seqCases, map[string]any{
			"regexp": promptRegex,
			"send":   p.DisablePage + "\n",
		})
	}
	seqCases = append(seqCases, map[string]any{
		"regexp": promptRegex,
		"send":   showCmd + "\n",
		"goto":   "Capture",
	})

	startMode := "C_SEQUENCE"
	if len(seqCases) < 2 {
		startMode = "C_ANY"
		seqCases = append([]map[string]any{
			{
				"regexp":         p.ErrorRegex,
				"result":         "R_FAILURE",
				"result_message": "device reported CLI error before backup",
				"goto":           "End",
			},
		}, seqCases...)
	}

	def := map[string]any{
		"name":        p.Name,
		"description": "Built-in read-only configuration backup FSM",
		"parameters": map[string]any{
			"default_timeout_ms": defaultMs,
			"global_timeout_ms":  globalMs,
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
						"regexp":         promptRegex,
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

func buildBuiltinBackupMachine(vendorSyntax string, p vendorProfile, configKind, promptRegex string, timeoutSeconds int) (*chasm.Machine, error) {
	showCmd, err := showCommandFor(vendorSyntax, p, configKind)
	if err != nil {
		return nil, err
	}
	if promptRegex == "" {
		promptRegex = p.PromptRegex
	}
	defaultMs, globalMs := normalizeTimeoutsMs(timeoutSeconds)

	seqCases := make([]*chasm.Case, 0, 3)
	if p.DisablePage != "" {
		seqCases = append(seqCases, &chasm.Case{
			Regexp: promptRegex,
			Send:   p.DisablePage + "\n",
		})
	}
	seqCases = append(seqCases, &chasm.Case{
		Regexp: promptRegex,
		Send:   showCmd + "\n",
		Goto:   "Capture",
	})

	startMode := chasm.CaseModeSequence
	if len(seqCases) < 2 {
		startMode = chasm.CaseModeAny
		seqCases = append([]*chasm.Case{
			{
				Regexp:           p.ErrorRegex,
				SetResult:        chasm.ResultFailure,
				SetResultMessage: "device reported CLI error before backup",
				Goto:             "End",
			},
		}, seqCases...)
	}

	return &chasm.Machine{
		Name:        p.Name,
		Description: "Built-in read-only configuration backup FSM",
		Parameters: chasm.Parameters{
			DefaultTimeout: time.Duration(defaultMs) * time.Millisecond,
			GlobalTimeout:  time.Duration(globalMs) * time.Millisecond,
			Variables:      chasm.Variables{},
		},
		States: []*chasm.State{
			{
				Name:        "Start",
				SendInitial: "\n",
				CaseMode:    startMode,
				Cases:       seqCases,
			},
			{
				Name:     "Capture",
				CaseMode: chasm.CaseModeAny,
				Cases: []*chasm.Case{
					{
						Regexp:           p.ErrorRegex,
						SetResult:        chasm.ResultFailure,
						SetResultMessage: "device reported CLI error during backup",
						Goto:             "End",
					},
					{
						Regexp:           promptRegex,
						SetResult:        chasm.ResultSuccess,
						SetResultMessage: "backup captured",
						Goto:             "End",
					},
				},
			},
		},
	}, nil
}

func normalizeTimeoutsMs(timeoutSeconds int) (defaultMs, globalMs int) {
	if timeoutSeconds <= 0 {
		timeoutSeconds = 60
	}
	globalMs = timeoutSeconds * 1000
	defaultMs = globalMs / 2
	if defaultMs <= 0 {
		defaultMs = 500
	}
	if defaultMs >= globalMs {
		globalMs = defaultMs + 1000
	}
	return defaultMs, globalMs
}

func detectCLIError(output string, p vendorProfile) string {
	re := p.errorRE
	if re == nil {
		if p.ErrorRegex == "" {
			return ""
		}
		var err error
		re, err = regexp.Compile(p.ErrorRegex)
		if err != nil {
			return ""
		}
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
