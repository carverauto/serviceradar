// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

use crate::arena::TableRowSink;
use crate::coalescer::TableCoalescer;
use crate::tables::TableId;
use crate::transforms::TransformOutputs;

pub(super) fn record_batch_summaries(
    msg_idx: u32,
    outputs: &mut TransformOutputs,
    sinks: &[TableRowSink],
    coalescers: &mut [TableCoalescer],
) {
    let stored = |table: TableId| sinks.get(table.index())
        .is_some_and(|s| !s.is_empty() && !s.discards_rows());
    if stored(TableId::MtrTraces) && let Some(m) = outputs.mtr.take() {
        coalescers[TableId::MtrTraces.index()].record_mtr_summary(msg_idx, m.command_id, m.target, m.agent_id);
    }
    if stored(TableId::DeviceAvailabilityTransitions) && !outputs.availability_uid.is_empty() {
        coalescers[TableId::DeviceAvailabilityTransitions.index()]
            .record_availability_uid(msg_idx, outputs.availability_uid.clone());
    }
    if stored(TableId::Events) {
        let batch = &mut coalescers[TableId::Events.index()];
        for row in &outputs.event_rows[..outputs.event_count] {
            if let Ok(value) = serde_json::from_str(row) {
                batch.record_event_summary(msg_idx, value);
            }
        }
    }
}
