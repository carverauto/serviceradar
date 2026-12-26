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

//! Gate W3: Carried fixes (#7812, #7833) and D13 fault injection E2E tests.
//!
//! Spawns a real `nats-server` (resolving `NATS_SERVER_BIN` / Bazel runfiles;
//! fails loudly if missing) and a local programmable fake HTTP/1.1 StarRocks
//! Stream Load server (`tokio::net::TcpListener`).
//!
//! Cases covered:
//! 1. Store outage longer than full retry backoff schedule -> zero `+TERM`,
//!    backoff `-NAK` + `+WPI` progress, every message stored after recovery (#7833).
//! 2. Overload responses (`too many versions`, `exceed http cuncurrent limit`)
//!    -> AIMD concurrency halves on overload and recovers after success streak (#7833).
//! 3. 1 poison message in a 64-message batch (`NumberFilteredRows > 0`) ->
//!    `BisectionPlan` isolates the 1 poison message, copies original bytes +
//!    headers + reason to `TELEMETRY_DLQ_V1`, calls `term_after_dlq` with
//!    `DlqPubAckProof`, and stores + acks the 63 healthy messages!
//! 4. Partial pull (#7812): pull 64 when 3 exist, publish 5 more -> immediate
//!    delivery without waiting for pull expiry.
//! 5. 16 exposure buckets where bucket 7 returns busy contention -> the other
//!    15 commit once and are NOT re-loaded; only bucket 7 retries immediately
//!    (no backoff, #7833); contention logs at `DEBUG` while lost ownership and
//!    unavailable session log at `WARN` (#7812).
//! 6. Refused publish to full `STATE_V1` (`DiscardNew`, `max_messages=1`) ->
//!    source message stays unacknowledged (not `-NAK`ed) until space frees,
//!    then commits and acks.
//! 7. Graceful SIGTERM handoff -> held messages return via immediate `-NAK`
//!    and a second consumer picks them up right away.

mod broker_faults;
mod harness;
mod store_faults;
