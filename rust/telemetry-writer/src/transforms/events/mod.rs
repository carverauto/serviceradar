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

//! Transforms for `events.>`, `pdns.ocsf`, `mqtt.events.>`, and `falco.logs`.
//!
//! Includes fail-open Horizon StarRocks projection and NATS status forwarding,
//! stateful alert candidate routing via `serviceradar_rule_index`, and shared
//! helpers reused by sibling transform modules.

mod axis_mqtt;
mod axis_rule;
pub(crate) mod collector;
mod falco;
mod finding;
mod helpers;
mod matching;
pub(crate) use matching::match_row;
mod horizon;
pub(crate) mod lazy_json;
pub(crate) use lazy_json::optional_text;
mod ocsf;

pub use axis_mqtt::transform_axis_mqtt;
pub use falco::transform_falco;
#[allow(unused_imports)]
pub(crate) use helpers::{
    EventRowFields, LogRowFields, epoch_i64_to_micros, json_str_or, make_state_input,
    non_empty_trimmed, parse_lazy_timestamp_micros, parse_timestamp_micros, parse_uuid_v7_bytes,
    parse_value_timestamp_micros, severity_name, sha256_hex, sink_for, status_name,
    write_event_row, write_log_row,
};
pub use ocsf::transform_events;

#[cfg(test)]
mod tests;
