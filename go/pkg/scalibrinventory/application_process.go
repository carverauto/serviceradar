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

package scalibrinventory

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"runtime"
	"runtime/debug"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

// ApplicationScanFlag is the command line flag that makes the scanner program
// do only the search for application libraries, see ServeApplicationScan.
const ApplicationScanFlag = "scan-applications"

const (
	// memoryLimitExitCode is not used by the Go runtime, which exits with 2.
	memoryLimitExitCode = 3
	memoryCheckInterval = 50 * time.Millisecond
	processWaitDelay    = 5 * time.Second
	processDirMode      = 0o770
	// applicationOutputShare is the part of max_output_bytes that the answer may
	// have. The report of the scan has every library in the bill of materials and
	// can have it in the delta again, next to the packages of the system.
	applicationOutputShare = 4
)

var (
	errApplicationTimeLimit   = errors.New("application scan reached its time limit")
	errApplicationMemoryLimit = errors.New("application scan reached its memory limit")
	errApplicationOutputLimit = errors.New("application scan found too much for max_output_bytes")
	errApplicationScanCrashed = errors.New("application scan ended early")
	errApplicationScanFailed  = errors.New("application scan failed")
)

// applicationResult is what the process of an application scan answers.
type applicationResult struct {
	Packages    []endpointinventory.Package       `json:"packages"`
	Diagnostics []endpointinventory.SourceSummary `json:"diagnostics"`
	Error       string                            `json:"error,omitempty"`
}

// runApplicationScan searches for application libraries in a process of its
// own. The readers parse files that any user of the host can write. When one of
// them crashes, hangs or fills the memory, only that process ends.
func runApplicationScan(ctx context.Context, cfg Config) (applicationResult, error) {
	program, err := os.Executable()
	if err != nil {
		return applicationResult{}, err
	}
	job, err := json.Marshal(cfg)
	if err != nil {
		return applicationResult{}, err
	}

	// The process cannot remove its temporary files when it is killed.
	if err := os.MkdirAll(cfg.TmpDir, processDirMode); err != nil {
		return applicationResult{}, err
	}
	temporary, err := os.MkdirTemp(cfg.TmpDir, "applications-")
	if err != nil {
		return applicationResult{}, err
	}
	defer func() { _ = os.RemoveAll(temporary) }()

	timeout := applicationScanTimeout(cfg)
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	command := exec.CommandContext(ctx, program, "-"+ApplicationScanFlag)
	command.Env = append(os.Environ(), "TMPDIR="+temporary)
	command.Stdin = bytes.NewReader(job)
	// What a crash prints can name files of users. It stays on the host.
	command.Stderr = os.Stderr
	command.WaitDelay = processWaitDelay
	stdout, err := command.StdoutPipe()
	if err != nil {
		return applicationResult{}, err
	}

	limit := cfg.MaxOutputBytes / applicationOutputShare
	var answer []byte
	if err = startInBackground(command); err == nil {
		// One byte more than allowed shows that there is more.
		answer, _ = io.ReadAll(io.LimitReader(stdout, limit+1))
		if int64(len(answer)) > limit {
			cancel()
		}
		err = command.Wait()
	}

	var exit *exec.ExitError
	switch {
	case int64(len(answer)) > limit:
		return applicationResult{}, fmt.Errorf("%w: %d", errApplicationOutputLimit, cfg.MaxOutputBytes)
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		return applicationResult{}, fmt.Errorf("%w: %s", errApplicationTimeLimit, timeout)
	case errors.As(err, &exit) && exit.ExitCode() == memoryLimitExitCode:
		return applicationResult{}, fmt.Errorf("%w: %d bytes", errApplicationMemoryLimit, cfg.ApplicationMaxMemory)
	case err != nil:
		return applicationResult{}, fmt.Errorf("%w: %w", errApplicationScanCrashed, err)
	}

	var result applicationResult
	if err := json.Unmarshal(answer, &result); err != nil {
		return applicationResult{}, fmt.Errorf("%w: %w", errApplicationScanCrashed, err)
	}
	if result.Error != "" {
		return applicationResult{}, fmt.Errorf("%w: %s", errApplicationScanFailed, result.Error)
	}

	return result, nil
}

// ServeApplicationScan is the other side of an application scan: it reads the
// configuration from input and writes the libraries of the host to output. It
// ends the process when it needs more memory than the configuration allows.
func ServeApplicationScan(ctx context.Context, input io.Reader, output io.Writer) error {
	var cfg Config
	if err := json.NewDecoder(input).Decode(&cfg); err != nil {
		return fmt.Errorf("read application scan configuration: %w", err)
	}

	limitMemory(cfg.ApplicationMaxMemory)

	result, err := readApplications(ctx, cfg)
	if err != nil {
		result = applicationResult{Error: err.Error()}
	}

	return json.NewEncoder(output).Encode(result)
}

func limitMemory(limit int64) {
	// The results are small. Most memory is what readers of large binaries no longer
	// use, and the garbage collector works harder from here on.
	debug.SetMemoryLimit(limit / 4)
	check := func() {
		if usedMemory() > uint64(limit) {
			os.Exit(memoryLimitExitCode)
		}
	}
	check()
	go func() {
		for range time.Tick(memoryCheckInterval) {
			check()
		}
	}()
}

// usedMemory returns what the Go runtime has taken from the system and not given
// back.
func usedMemory() uint64 {
	var memory runtime.MemStats
	runtime.ReadMemStats(&memory)

	return memory.Sys - memory.HeapReleased
}
