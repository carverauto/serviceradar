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

const maxCaptureBytes = maxTotalResultBytes + 64*1024

type segmentSpan struct {
	sent  string
	start int
	end   int
}

type sessionCapture struct {
	rw         io.ReadWriter
	spans      []segmentSpan
	buf        bytes.Buffer
	mu         sync.Mutex
	totalBytes int
	overflow   bool
}

func newSessionCapture(rw io.ReadWriter) *sessionCapture {
	return &sessionCapture{
		rw:    rw,
		spans: []segmentSpan{{}},
	}
}

func (sc *sessionCapture) Write(p []byte) (int, error) {
	sc.mu.Lock()
	pos := sc.buf.Len()
	sc.spans = append(sc.spans, segmentSpan{sent: string(p), start: pos, end: pos})
	sc.mu.Unlock()
	return sc.rw.Write(p)
}

func (sc *sessionCapture) Read(p []byte) (int, error) {
	n, err := sc.rw.Read(p)
	if n > 0 {
		sc.mu.Lock()
		if sc.totalBytes+n > maxCaptureBytes {
			sc.overflow = true
			sc.mu.Unlock()
			return 0, errResultTooLarge
		}
		sc.buf.Write(p[:n])
		sc.spans[len(sc.spans)-1].end = sc.buf.Len()
		sc.totalBytes += n
		sc.mu.Unlock()
	}
	return n, err
}

func (sc *sessionCapture) reset() {
	sc.mu.Lock()
	sc.buf.Reset()
	clear(sc.spans)
	sc.spans = append(sc.spans[:0], segmentSpan{})
	sc.totalBytes = 0
	sc.overflow = false
	sc.mu.Unlock()
}

func (sc *sessionCapture) overflowed() bool {
	sc.mu.Lock()
	v := sc.overflow
	sc.mu.Unlock()
	return v
}

func resolvePromptRE(pattern, defaultPattern string, compiled *regexp.Regexp) *regexp.Regexp {
	if pattern == "" || pattern == defaultPattern {
		if compiled != nil {
			return compiled
		}
		pattern = defaultPattern
	}
	if pattern == "" {
		return nil
	}
	re, _ := regexp.Compile(pattern)
	return re
}

func extractOperationBody(req commandRequest, p vendorProfile, sp sessionPrompts, capture *sessionCapture, includesImplicitDefaults bool) (string, string) {
	promptRE := resolvePromptRE(sp.opRegex, p.PromptRegex, p.promptRE)
	cfgPromptRE := resolvePromptRE(sp.cfgRegex, p.ConfigPromptRegex, p.cfgPromptRE)

	capture.mu.Lock()
	defer capture.mu.Unlock()
	raw := capture.buf.Bytes()

	if req.Operation == operationBackup {
		showCmd, _, err := showCommandForWithOptions(req.VendorSyntax, p, req.ConfigKind, includesImplicitDefaults)
		if err != nil {
			return "", err.Error()
		}
		for i := len(capture.spans) - 1; i >= 0; i-- {
			sentTrim := strings.TrimSpace(capture.spans[i].sent)
			if sentTrim == showCmd {
				seg := string(raw[capture.spans[i].start:capture.spans[i].end])
				cleaned := cleanCommandOutput(seg, sentTrim, promptRE)
				if cliErr := detectCLIError(cleaned, p); cliErr != "" {
					return "", cliErr
				}
				return cleaned, ""
			}
		}
		return "", "show_command_not_observed"
	}

	var combined strings.Builder
	for _, span := range capture.spans {
		sentTrim := strings.TrimSpace(span.sent)
		if sentTrim == "" || sentTrim == p.DisablePage {
			continue
		}
		seg := string(raw[span.start:span.end])
		cleaned := cleanCommandOutput(seg, sentTrim, promptRE)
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
