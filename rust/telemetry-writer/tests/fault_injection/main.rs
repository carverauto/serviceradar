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
mod broker_faults;
mod cnpg;
mod harness;
mod store_faults;
