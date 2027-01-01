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
	"bytes"
	"io"
	"regexp"
	"strings"
	"sync"
)

type commandSegment struct {
	sent     string
	received bytes.Buffer
}

type sessionCapture struct {
	rw       io.ReadWriter
	mu       sync.Mutex
	segments []*commandSegment
}

func newSessionCapture(rw io.ReadWriter) *sessionCapture {
	return &sessionCapture{
		rw:       rw,
		segments: []*commandSegment{{sent: ""}},
	}
}

func (sc *sessionCapture) Write(p []byte) (int, error) {
	sc.mu.Lock()
	sc.segments = append(sc.segments, &commandSegment{sent: string(p)})
	sc.mu.Unlock()
	return sc.rw.Write(p)
}

func (sc *sessionCapture) Read(p []byte) (int, error) {
	n, err := sc.rw.Read(p)
	if n > 0 {
		sc.mu.Lock()
		sc.segments[len(sc.segments)-1].received.Write(p[:n])
		sc.mu.Unlock()
	}
	return n, err
}

func (sc *sessionCapture) reset() {
	sc.mu.Lock()
	sc.segments = []*commandSegment{{sent: ""}}
	sc.mu.Unlock()
}

func (sc *sessionCapture) snapshot() []struct {
	sent string
	recv string
} {
	sc.mu.Lock()
	defer sc.mu.Unlock()
	out := make([]struct {
		sent string
		recv string
	}, len(sc.segments))
	for i, seg := range sc.segments {
		out[i].sent = seg.sent
		out[i].recv = seg.received.String()
	}
	return out
}

func extractOperationBody(req commandRequest, p vendorProfile, sp sessionPrompts, capture *sessionCapture) (string, string) {
	segs := capture.snapshot()
	opPattern := sp.opRegex
	if opPattern == "" {
		opPattern = p.PromptRegex
	}
	cfgPattern := sp.cfgRegex
	if cfgPattern == "" {
		cfgPattern = p.ConfigPromptRegex
	}
	promptRE, _ := regexp.Compile(opPattern)
	cfgPromptRE, _ := regexp.Compile(cfgPattern)

	if req.Operation == operationBackup {
		showCmd, err := showCommandFor(req.VendorSyntax, p, req.ConfigKind)
		if err != nil {
			return "", err.Error()
		}
		for i := len(segs) - 1; i >= 0; i-- {
			sentTrim := strings.TrimSpace(segs[i].sent)
			if sentTrim == showCmd {
				cleaned := cleanCommandOutput(segs[i].recv, sentTrim, promptRE)
				if cliErr := detectCLIError(cleaned, p); cliErr != "" {
					return "", cliErr
				}
				return cleaned, ""
			}
		}
		return "", "show_command_not_observed"
	}

	var combined strings.Builder
	for _, seg := range segs {
		sentTrim := strings.TrimSpace(seg.sent)
		if sentTrim == "" || sentTrim == p.DisablePage {
			continue
		}
		cleaned := cleanCommandOutput(seg.recv, sentTrim, promptRE)
		if cfgPromptRE != nil {
			cleaned = stripTrailingPromptLine(cleaned, cfgPromptRE)
		}
		if cliErr := detectCLIError(cleaned, p); cliErr != "" {
			return "", cliErr
		}
		combined.WriteString(cleaned)
	}
	return combined.String(), ""
}

func cleanCommandOutput(raw string, sentCmd string, promptRE *regexp.Regexp) string {
	out := raw

	// Surgically strip the echoed command line at the start without normalizing
	// line endings inside the captured configuration body.
	if sentCmd != "" {
		if idx := strings.IndexByte(out, '\n'); idx >= 0 {
			if strings.TrimSpace(out[:idx]) == sentCmd {
				out = out[idx+1:]
			}
		}
	}

	return stripTrailingPromptLine(out, promptRE)
}

func stripTrailingPromptLine(out string, promptRE *regexp.Regexp) string {
	if promptRE == nil || out == "" {
		return out
	}
	trimmedRight := strings.TrimRight(out, "\r\n")
	lastNL := strings.LastIndexByte(trimmedRight, '\n')
	if lastNL < 0 {
		if promptRE.MatchString(trimmedRight) {
			return ""
		}
		return out
	}
	tailLine := trimmedRight[lastNL+1:]
	if promptRE.MatchString(tailLine) {
		return trimmedRight[:lastNL+1]
	}
	return out
}
