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

package agent

import (
	"context"
	"sync"

	"github.com/tetratelabs/wazero"
)

// heldPluginModules keeps the compiled plugin of each assignment that runs often
// and briefly: one with a controlled or prepared camera, or one that listens for
// camera events. The shared compilation cache drops a module when its last run
// ends, and such runs rarely overlap, so without this every move, stop and batch
// of events would compile the whole plugin again. Each run still gets its own
// instance. The zero value is ready to use.
type heldPluginModules struct {
	mu   sync.Mutex
	held map[string]heldPluginModule // by assignment ID
}

type heldPluginModule struct {
	contentHash string
	compiled    wazero.CompiledModule
}

func (h *heldPluginModules) holds(assignmentID, contentHash string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.held[assignmentID].contentHash == contentHash
}

// put takes over compiled and gives up what the assignment held before.
func (h *heldPluginModules) put(ctx context.Context, assignmentID string, module heldPluginModule) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if old, ok := h.held[assignmentID]; ok {
		_ = old.compiled.Close(ctx)
	}
	if h.held == nil {
		h.held = make(map[string]heldPluginModule)
	}
	h.held[assignmentID] = module
}

func (h *heldPluginModules) release(assignmentID string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if old, ok := h.held[assignmentID]; ok {
		_ = old.compiled.Close(context.Background())
		delete(h.held, assignmentID)
	}
}

// holdPluginModule compiles module into held for the assignment's coming runs,
// unless that is already done. A module that does not compile is left for the
// run to report.
func (m *PluginManager) holdPluginModule(ctx context.Context, held *heldPluginModules, assignment *pluginAssignment, module pluginModule) {
	if m.compilationCache == nil || held.holds(assignment.AssignmentID, module.contentHash) {
		return
	}
	// The compiled code belongs to the shared cache and outlives this runtime.
	runtime := wazero.NewRuntimeWithConfig(ctx, m.newRuntimeConfig(assignment.Resources.RequestedMemoryMB))
	defer func() { _ = runtime.Close(ctx) }()
	compiled, err := runtime.CompileModule(ctx, module.wasm)
	if err != nil {
		return
	}
	held.put(ctx, assignment.AssignmentID, heldPluginModule{contentHash: module.contentHash, compiled: compiled})
}

// CameraPTZRevision changes with anything that what a PTZ run learned about an
// assignment's camera depends on: its plugin, parameters, credential and
// permissions. It is empty when the assignment does not run here.
func (m *PluginManager) CameraPTZRevision(assignmentID string) string {
	assignment, ok := m.lookupRunnerAssignment(assignmentID)
	if !ok {
		return ""
	}
	return assignment.generation
}

// ReleaseCameraPTZ frees what the PTZ runs of an assignment share, once no
// camera of it is controlled or prepared.
func (m *PluginManager) ReleaseCameraPTZ(assignmentID string) {
	if m != nil {
		m.cameraPTZModules.release(assignmentID)
	}
}
