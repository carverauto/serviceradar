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
	"os/exec"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestOnlyTheStartedProcessRunsInTheBackground(t *testing.T) {
	niceness := func(start func(*exec.Cmd) error) string {
		var output bytes.Buffer
		command := exec.CommandContext(t.Context(), "nice")
		command.Stdout = &output
		require.NoError(t, start(command))
		require.NoError(t, command.Wait())

		return strings.TrimSpace(output.String())
	}
	before := niceness((*exec.Cmd).Start)

	require.Equal(t, "19", niceness(startInBackground))
	for range 20 {
		require.Equal(t, before, niceness((*exec.Cmd).Start), "the scanner itself must keep its priority")
	}
}
