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

package verticalslice

import (
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
	"testing"
	"time"
)

// ---------------------------------------------------------------------------
// Ingest probe: observation and fault injection inside the core release.
//
// installIngestProbe starts an Agent registered as :vslice_edge_record_probe
// in the core node and installs the EdgeRecord processor's test-only hook
// (see "Test-only ingest hook" in ServiceRadar.EventWriter.Processors.
// EdgeRecord's moduledoc). Every hook call is recorded as (event_id, point,
// n), where n counts that event's calls at that point, so n == 2 at the same
// point is a second delivery of the event. A plan armed for one (event_id,
// point, n) makes that single call hold until released, raise, or both.
// Nothing here changes how the production consumer receives, NAKs or
// redelivers a message: a raise fails the batch the way any processor
// exception does.
// ---------------------------------------------------------------------------

const (
	probeBeforeCommit      = "before_commit"
	probeTransactionResult = "transaction_result"

	probeRaise         = "raise"
	probeHold          = "hold"
	probeHoldThenRaise = "hold_then_raise"
)

// ingestProbeInstallExpr is evaluated once in the core node. A hold that is
// never released (a failed subtest) ends after 60s, below the durable's 120s
// AckWait, so a stuck probe cannot wedge the consumer for the rest of the run.
const ingestProbeInstallExpr = `
if Process.whereis(:vslice_edge_record_probe) == nil do
  {:ok, _pid} = Agent.start(fn -> %{plans: %{}, obs: []} end, name: :vslice_edge_record_probe)
end

Application.put_env(:serviceradar_core, :edge_record_ingest_test_hook, fn point, event_id, result ->
  caller = self()

  {action, n} =
    Agent.get_and_update(:vslice_edge_record_probe, fn st ->
      n = Enum.count(st.obs, fn o -> o.event_id == event_id and o.point == point end) + 1
      obs = %{event_id: event_id, point: point, n: n, result: result, pid: caller}
      {{Map.get(st.plans, {event_id, point, n}, :pass), n}, %{st | obs: st.obs ++ [obs]}}
    end)

  if action in [:hold, :hold_then_raise] do
    receive do
      {:vslice_release, ^event_id, ^point, ^n} -> :ok
    after
      60_000 -> :ok
    end
  end

  if action in [:raise, :hold_then_raise] do
    raise "vertical_slice_test injected fault at #{point}, call #{n}"
  end

  :ok
end)

IO.puts("probe installed")
`

// ingestObservationsExpr prints one "obs|point|n|tag" line per recorded hook
// call for __EVENT_ID__, in call order.
const ingestObservationsExpr = `
id = Base.decode16!("__EVENT_ID__", case: :lower)

:vslice_edge_record_probe
|> Agent.get(fn st -> Enum.filter(st.obs, fn o -> o.event_id == id end) end)
|> Enum.each(fn o ->
  tag =
    case o.result do
      {:ok, outcome} ->
        "ok:#{outcome}"

      {:error, {:delivery_slot_conflict, %{record_sha256: sha}}} ->
        "error:delivery_slot_conflict:" <> Base.encode16(sha, case: :lower)

      other ->
        "other:" <> inspect(other, limit: 20)
    end

  IO.puts("obs|#{o.point}|#{o.n}|#{tag}")
end)
`

// ingestProbeReleaseExpr sends the release message to the process holding
// call __N__ at __POINT__ for __EVENT_ID__.
const ingestProbeReleaseExpr = `
id = Base.decode16!("__EVENT_ID__", case: :lower)

held =
  Agent.get(:vslice_edge_record_probe, fn st ->
    Enum.find(st.obs, fn o -> o.event_id == id and o.point == :__POINT__ and o.n == __N__ end)
  end)

case held do
  nil ->
    IO.puts("missing")

  o ->
    send(o.pid, {:vslice_release, id, o.point, o.n})
    IO.puts("released")
end
`

// ingestObservation is one recorded hook call. Tag is "ok:<outcome>",
// "error:delivery_slot_conflict:<hex record_sha256 of the existing binding>",
// or "other:<inspected result>".
type ingestObservation struct {
	Point string
	N     int
	Tag   string
}

func (h *harness) installIngestProbe(t *testing.T) {
	t.Helper()
	out, err := h.coreProc.RPC(t.Context(), ingestProbeInstallExpr, rpcTimeout)
	if err != nil {
		t.Fatalf("install ingest probe: %v", err)
	}
	if out != "probe installed" {
		t.Fatalf("install ingest probe: unexpected output %q", out)
	}
}

func (h *harness) armIngestProbe(t *testing.T, eventID []byte, point string, n int, action string) {
	t.Helper()
	expr := fmt.Sprintf(
		`Agent.update(:vslice_edge_record_probe, fn st -> %%{st | plans: Map.put(st.plans, {Base.decode16!(%q, case: :lower), :%s, %d}, :%s)} end); IO.puts("armed")`,
		hex.EncodeToString(eventID), point, n, action,
	)
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil || out != "armed" {
		t.Fatalf("arm ingest probe (%s call %d -> %s): output %q, err %v", point, n, action, out, err)
	}
}

func (h *harness) releaseIngestProbe(t *testing.T, eventID []byte, point string, n int) {
	t.Helper()
	expr := strings.NewReplacer(
		"__EVENT_ID__", hex.EncodeToString(eventID), "__POINT__", point, "__N__", strconv.Itoa(n),
	).Replace(ingestProbeReleaseExpr)
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil || out != "released" {
		t.Fatalf("release ingest probe (%s call %d): output %q, err %v", point, n, out, err)
	}
}

func (h *harness) ingestObservations(t *testing.T, eventID []byte) []ingestObservation {
	t.Helper()
	expr := strings.ReplaceAll(ingestObservationsExpr, "__EVENT_ID__", hex.EncodeToString(eventID))
	out, err := h.coreProc.RPC(t.Context(), expr, rpcTimeout)
	if err != nil {
		t.Fatalf("read ingest probe observations: %v", err)
	}

	var obs []ingestObservation
	for _, line := range strings.Split(out, "\n") {
		parts := strings.SplitN(strings.TrimSpace(line), "|", 4)
		if len(parts) != 4 || parts[0] != "obs" {
			continue
		}
		n, err := strconv.Atoi(parts[2])
		if err != nil {
			t.Fatalf("unparsable ingest probe line %q: %v", line, err)
		}
		obs = append(obs, ingestObservation{Point: parts[1], N: n, Tag: parts[3]})
	}
	return obs
}

// waitIngestObservation polls until the probe has recorded call n at point
// for eventID, and fails t if the probe never gets there.
func (h *harness) waitIngestObservation(t *testing.T, eventID []byte, point string, n int) ingestObservation {
	t.Helper()
	deadline := time.Now().Add(pollTimeout)
	for {
		seen := h.ingestObservations(t, eventID)
		for _, o := range seen {
			if o.Point == point && o.N == n {
				return o
			}
		}
		if !time.Now().Before(deadline) {
			t.Logf("pipeline diagnostics at timeout:\n%s", h.pipelineDiagnostics(t))
			t.Fatalf("Core edge ledger never reached %s call %d for event %x within %s (observed %+v); see %s in this test's undeclared outputs",
				point, n, eventID, pollTimeout, seen, h.preservedLogName(h.coreProc.stderrPath))
		}
		time.Sleep(pollInterval)
	}
}
