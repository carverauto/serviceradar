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

//! Transforms for Trivy reports, Kubernetes inventory snapshots, BMP router
//! state, and analytics/causal signals (`arancini.*`,
//! `siem.events.>`, `signals.analytics.*`).

mod edge_prediction;
pub(super) use edge_prediction::reusable_prediction;
pub use edge_prediction::transform_analytics_signals;

mod bmp_analytics;
mod bmp_router;
mod kubernetes;
mod trivy_k8s;
mod trivy_severity;

pub use bmp_router::transform_bmp_router_state;
pub use kubernetes::{transform_k8s_nodes, transform_k8s_public_endpoints};
pub use trivy_k8s::transform_trivy;

#[cfg(test)]
mod analytics_tests;
#[cfg(test)]
mod bmp_tests;
#[cfg(test)]
mod tests;
