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

//! Transforms for `rum.beacons.>`, `availability.transitions.>`,
//! `mtr.results.>`, and `scans.results.>`.

mod availability;
mod mtr_fields;
mod mtr_scans;
pub(crate) use mtr_scans::MtrBroadcast;
mod rum;
mod rum_proto;

pub use availability::transform_availability_transitions;
pub(crate) use mtr_scans::{MtrResultContext, write_mtr_result_json};
pub use mtr_scans::{transform_adhoc_scan, transform_mtr};
pub use rum::transform_rum_beacons;

#[cfg(test)]
mod tests;
