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

package addon

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"syscall"
	"time"

	goplugin "github.com/hashicorp/go-plugin"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/emptypb"
)

const (
	// pluginShutdownMethod is go-plugin's request to a plugin to stop. Go
	// add-ons serve it; Rust add-ons stop on SIGTERM instead.
	pluginShutdownMethod = "/plugin.GRPCController/Shutdown"
	shutdownCallTimeout  = time.Second
	exitPollInterval     = 10 * time.Millisecond
)

// addonProcess is one add-on subprocess. Ending the run does not kill it: it is
// asked to stop, may finish its work, and is killed after stopTimeout.
type addonProcess struct {
	cmd         *exec.Cmd
	stopTimeout time.Duration
	// terminate sends SIGTERM, and SIGKILL if the process is still there after
	// stopTimeout.
	terminate context.CancelFunc
	client    *goplugin.Client
	// protocol is nil until the add-on completed its handshake.
	protocol goplugin.ClientProtocol
}

func newAddonProcess(ctx context.Context, spec Spec, stopTimeout time.Duration) *addonProcess {
	ctx, terminate := context.WithCancel(context.WithoutCancel(ctx))
	// The path comes from a verified, signed add-on artifact.
	cmd := exec.CommandContext(ctx, spec.BinaryPath, spec.Args...)
	cmd.Cancel = func() error {
		err := cmd.Process.Signal(syscall.SIGTERM)
		if err == nil || errors.Is(err, os.ErrProcessDone) {
			return err
		}
		// Windows has no SIGTERM.
		return cmd.Process.Kill()
	}
	cmd.WaitDelay = stopTimeout
	return &addonProcess{cmd: cmd, stopTimeout: stopTimeout, terminate: terminate}
}

// connect starts the process and waits for its handshake. When ctx ends in the
// meantime the process is asked to stop.
func (p *addonProcess) connect(ctx context.Context) (goplugin.ClientProtocol, error) {
	defer context.AfterFunc(ctx, p.terminate)()
	protocol, err := p.client.Client()
	if err == nil {
		p.protocol = protocol
	}
	return protocol, err
}

// stop returns once the process has ended.
func (p *addonProcess) stop() {
	defer p.terminate()
	if p.cmd.Process == nil {
		return
	}
	if !p.client.Exited() {
		if !p.askToShutDown() {
			p.terminate()
		}
		p.waitForExit()
	}
	if !p.client.Exited() {
		_ = p.cmd.Process.Kill()
	}
	p.client.Kill()
}

// askToShutDown reports whether the add-on took the request. A Go add-on closes
// its server while it answers, so a lost connection counts as taken.
func (p *addonProcess) askToShutDown() bool {
	rpc, ok := p.protocol.(*goplugin.GRPCClient)
	if !ok {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), shutdownCallTimeout)
	defer cancel()
	err := rpc.Conn.Invoke(ctx, pluginShutdownMethod, &emptypb.Empty{}, &emptypb.Empty{})
	return err == nil || status.Code(err) == codes.Unavailable
}

// waitForExit polls, because go-plugin waits for the process itself and only
// tells whether it has ended.
func (p *addonProcess) waitForExit() {
	timeout := time.NewTimer(p.stopTimeout)
	defer timeout.Stop()
	ticker := time.NewTicker(exitPollInterval)
	defer ticker.Stop()
	for !p.client.Exited() {
		select {
		case <-timeout.C:
			return
		case <-ticker.C:
		}
	}
}
