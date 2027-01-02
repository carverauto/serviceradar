/*
 * Copyright 2027 Carver Automation Corporation.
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
	"testing"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	"github.com/stretchr/testify/require"
)

// randomGetTestModule imports wasi_snapshot_preview1.random_get and
// env.submit_result, writes 16 random bytes to linear memory offset 0, and
// submits them back to the host.
func randomGetTestModule() []byte {
	section := func(id byte, content []byte) []byte {
		return append(append([]byte{id}, wasmULEB128(uint32(len(content)))...), content...)
	}
	name := func(value string) []byte {
		return append(wasmULEB128(uint32(len(value))), value...)
	}

	types := []byte{
		0x02,
		0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // (i32, i32) -> i32
		0x60, 0x00, 0x00, // () -> ()
	}

	imports := make([]byte, 1, 64)
	imports[0] = 0x02 // two imports
	imports = append(imports, name("wasi_snapshot_preview1")...)
	imports = append(imports, name("random_get")...)
	imports = append(imports, 0x00, 0x00) // func idx 0, type 0
	imports = append(imports, name("env")...)
	imports = append(imports, name("submit_result")...)
	imports = append(imports, 0x00, 0x00) // func idx 1, type 0

	functions := []byte{0x01, 0x01}    // func idx 2, type 1
	memory := []byte{0x01, 0x00, 0x01} // one memory, min one page

	exports := append([]byte{0x02}, name("memory")...)
	exports = append(exports, 0x02, 0x00)
	exports = append(exports, name("run_action")...)
	exports = append(exports, 0x00, 0x02)

	body := []byte{
		0x00,       // no locals
		0x41, 0x00, // i32.const 0 (buf ptr)
		0x41, 0x10, // i32.const 16 (buf len)
		0x10, 0x00, // call random_get
		0x1a,       // drop
		0x41, 0x00, // i32.const 0 (ptr)
		0x41, 0x10, // i32.const 16 (len)
		0x10, 0x01, // call submit_result
		0x1a, // drop
		0x0b, // end
	}
	code := append([]byte{0x01}, wasmULEB128(uint32(len(body)))...)
	code = append(code, body...)

	module := []byte{0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00}
	for _, s := range [][]byte{
		section(1, types),
		section(2, imports),
		section(3, functions),
		section(5, memory),
		section(7, exports),
		section(10, code),
	} {
		module = append(module, s...)
	}
	return module
}

func TestExecuteActionWithWasmUsesCryptographicRandomSource(t *testing.T) {
	t.Parallel()

	manager := NewPluginManager(t.Context(), PluginManagerConfig{
		Logger: logger.NewTestLogger(),
	})
	assignment := &pluginAssignment{
		AssignmentID: "assign-random-check",
		PluginID:     "random-check",
		Entrypoint:   "run_action",
		Capabilities: map[string]bool{"submit_result": true},
		Resources:    pluginResources{RequestedMemoryMB: 16},
	}
	wasm := randomGetTestModule()

	first, err := manager.executeActionWithWasm(t.Context(), assignment, "run_action", wasm, nil, nil, nil, nil)
	require.NoError(t, err)
	require.Len(t, first, 16)

	second, err := manager.executeActionWithWasm(t.Context(), assignment, "run_action", wasm, nil, nil, nil, nil)
	require.NoError(t, err)
	require.Len(t, second, 16)

	require.NotEqual(t, first, second, "WASI random_get must not repeat deterministic output across runs")
}
