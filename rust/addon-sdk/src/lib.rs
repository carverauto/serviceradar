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

//! Rust helper for ServiceRadar native agent add-ons (issue 3425).
//!
//! The agent supervises `agent-sidecar` add-ons with HashiCorp `go-plugin`. That
//! library lives on the Go host side, but it defines a *language-neutral wire
//! protocol*: a handshake line on stdout, gRPC over a Unix-domain socket, and
//! (optionally) AutoMTLS where the host and the plugin exchange self-signed
//! certificates over the environment. This crate implements the plugin (server)
//! half of that protocol in Rust so a Rust add-on is launched and supervised by
//! the agent's *existing, unmodified* go-plugin client.
//!
//! An add-on author implements [`Addon`] (Info / Configure / Health and,
//! optionally, RunCommand / telemetry) and calls [`serve`] from `main`:
//!
//! ```ignore
//! #[tokio::main]
//! async fn main() {
//!     addon_sdk::serve(MyAddon::default()).await;
//! }
//! ```
//!
//! The handshake/transport contract this crate implements is documented in
//! `openspec/changes/add-native-addon-rust-sdk/` and mirrors
//! `github.com/hashicorp/go-plugin@v1.8.0` exactly (see [`handshake`] and
//! [`tls`]).

pub mod handshake;
mod records;
pub mod tls;

mod server;

/// Generated tonic/prost stubs for `proto/agent/addon/v1/addon.proto`.
///
/// This is the gRPC contract shared verbatim with the Go SDK
/// (`go/pkg/addon`); the agent dispenses the `addon` plugin and calls these
/// three RPCs over the supervised connection.
pub mod pb {
    tonic::include_proto!("serviceradar.agent.addon.v1");
}

/// Generated prost stubs for the discovery envelope an add-on wraps device
/// observations in.
///
/// The envelope's `schema` field is a STRING on purpose: adding an observation
/// type is one registry entry in the control plane, with no proto edit, no
/// regeneration, and no agent change. Add a schema, never a payload kind.
pub mod discovery_pb {
    tonic::include_proto!("serviceradar.agent.discovery.v1");
}

/// Generated prost stubs for the canonical ServiceRadar metric envelope.
pub mod metric_pb {
    pub use serviceradar_metric_proto::pb::*;
}

use std::pin::Pin;

use async_trait::async_trait;
use tokio_stream::Stream;

pub use server::ServeError;
pub use server::serve;
pub use server::serve_on_listener;

pub use records::{
    CAPABILITY_MEDIA_DIGEST_FEED_V1, CAPABILITY_RECORD_RELAY_V1, CAPABILITY_RECORD_RETURN_V1,
    MAX_ADDON_RECORD_PAYLOAD_BYTES, MAX_RECORD_RETURN_PAYLOAD_BYTES, MEDIA_DIGEST_BYTES,
    MediaDigestAckStream, MediaDigestStream, RecordRelayAckStream, RecordRelayStream,
    RecordReturnAckStream, RecordReturnStream,
};

/// Capability advertised by add-ons that support native telemetry streaming.
pub const CAPABILITY_NATIVE_TELEMETRY_V1: &str = "native-telemetry:v1";

/// Capability advertised by add-ons that serve the acked OTLP relay stream
/// (`AddonService.RelayOtlp`). Unlike [`CAPABILITY_NATIVE_TELEMETRY_V1`]
/// (lossy, fire-and-forget), relay frames carry a persistent monotonic
/// `relay_id` and stay in the add-on's durable spool until the agent acks
/// them after gateway acceptance, giving at-least-once delivery.
pub const CAPABILITY_OTLP_RELAY_V1: &str = "otlp-relay:v1";

/// Capability advertised by add-ons that consume the agent's local metric feed
/// (`AddonService.StreamMetricFeed`) to analyze samples at the edge before they
/// are shipped upstream — e.g. per-series anomaly detection.
pub const CAPABILITY_METRIC_FEED_V1: &str = "metric-feed:v1";

pub const SIGNAL_SCHEMA_METADATA_PRODUCER_ID: &str = "serviceradar.signal_schema.producer_id";
pub const SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION: &str =
    "serviceradar.signal_schema.producer_version";
pub const SIGNAL_SCHEMA_METADATA_SCHEMA_ID: &str = "serviceradar.signal_schema.schema_id";
pub const SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION: &str = "serviceradar.signal_schema.schema_version";
pub const SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID: &str =
    "serviceradar.signal_schema.display_contract_id";
pub const SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION: &str =
    "serviceradar.signal_schema.display_contract_version";
pub const SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT: &str =
    "serviceradar.signal_schema.display_contract";
pub const SIGNAL_SCHEMA_METADATA_SIGNAL_TYPE: &str = "serviceradar.signal_schema.signal_type";
pub const SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND: &str = "serviceradar.signal_schema.payload_kind";
pub const METRIC_ENVELOPE_SCHEMA_VERSION: &str = "serviceradar.metric.v1";

/// Stream item type used by [`Addon::stream_telemetry`].
pub type TelemetryStream =
    Pin<Box<dyn Stream<Item = Result<pb::TelemetryBatch, tonic::Status>> + Send + 'static>>;

/// Outbound frame stream returned by [`Addon::relay_otlp`] (add-on -> agent).
pub type OtlpRelayStream =
    Pin<Box<dyn Stream<Item = Result<pb::OtlpRelayFrame, tonic::Status>> + Send + 'static>>;

/// Inbound ack-watermark stream passed to [`Addon::relay_otlp`]
/// (agent -> add-on). The server adapter boxes tonic's request stream into
/// this alias so implementations (and tests) are not tied to a transport.
pub type OtlpRelayAckStream =
    Pin<Box<dyn Stream<Item = Result<pb::OtlpRelayAck, tonic::Status>> + Send + 'static>>;

/// Inbound metric-feed frame stream (agent -> add-on) passed to
/// [`Addon::stream_metric_feed`]. Each frame carries an encoded
/// `serviceradar.metric.v1.MetricBatch` the add-on analyzes locally.
pub type MetricFeedStream =
    Pin<Box<dyn Stream<Item = Result<pb::MetricFeedFrame, tonic::Status>> + Send + 'static>>;

/// Outbound ack-watermark stream returned by [`Addon::stream_metric_feed`]
/// (add-on -> agent) for cumulative flow control over the metric feed.
pub type MetricFeedAckStream =
    Pin<Box<dyn Stream<Item = Result<pb::MetricFeedAck, tonic::Status>> + Send + 'static>>;

/// Coarse health of an add-on, mirroring `HealthResponse.Status` in the proto
/// and the Go `addon.HealthStatus` enum.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HealthStatus {
    Unspecified,
    Healthy,
    Degraded,
    Unhealthy,
}

impl HealthStatus {
    /// Maps to the generated proto enum value.
    pub fn to_proto(self) -> pb::health_response::Status {
        match self {
            HealthStatus::Unspecified => pb::health_response::Status::Unspecified,
            HealthStatus::Healthy => pb::health_response::Status::Healthy,
            HealthStatus::Degraded => pb::health_response::Status::Degraded,
            HealthStatus::Unhealthy => pb::health_response::Status::Unhealthy,
        }
    }
}

/// The add-on's stable identity, version, and advertised capabilities.
#[derive(Debug, Clone, Default)]
pub struct Info {
    pub id: String,
    pub version: String,
    pub capabilities: Vec<String>,
}

/// Result of applying operator-selected configuration.
#[derive(Debug, Clone, Default)]
pub struct ConfigureResult {
    /// A stable hash of the applied configuration for agent-side change detection.
    pub config_hash: String,
    pub accepted: bool,
    /// A bounded diagnostic when `accepted` is false.
    pub error: String,
}

/// Result of a health probe.
#[derive(Debug, Clone)]
pub struct Health {
    pub status: HealthStatus,
    pub version: String,
    /// A bounded explanation when `status` is not `Healthy`. Prose for a human;
    /// the agent must not parse it.
    pub degradation_reason: String,
    /// Bounded, STRUCTURED capability state the agent reads to make decisions --
    /// e.g. netprobe's privilege level and fingerprint corpus revisions, which
    /// become the sweep banner-grab capability status.
    ///
    /// Not trusted for identity or authorization: this is the add-on describing
    /// its own runtime.
    pub details: std::collections::BTreeMap<String, String>,
}

/// Generic command invocation delivered by the agent to a native add-on.
///
/// The control plane owns scheduling and dispatch. The command reaches the
/// add-on only through the normal edge path: core/web-ng -> agent-gateway ->
/// agent -> local add-on gRPC. Add-ons should treat `payload_json` as the
/// package-declared command payload and return a bounded JSON response when
/// useful.
#[derive(Debug, Clone, Default)]
pub struct CommandRequest {
    pub command_id: String,
    pub command_type: String,
    pub action_id: String,
    pub schema: String,
    pub payload_json: Vec<u8>,
    pub deadline_unix: i64,
    pub metadata: std::collections::HashMap<String, String>,
}

/// Generic command result returned from [`Addon::run_command`].
#[derive(Debug, Clone, Default)]
pub struct CommandResult {
    pub success: bool,
    pub message: String,
    pub payload_json: Vec<u8>,
    pub metadata: std::collections::HashMap<String, String>,
}

mod telemetry;
pub use telemetry::*;
pub mod ocsf;
pub use ocsf::ocsf_event_record;

impl Default for Health {
    fn default() -> Self {
        Health {
            status: HealthStatus::Healthy,
            version: String::new(),
            degradation_reason: String::new(),
            details: Default::default(),
        }
    }
}

/// The clean Rust contract an add-on implements; mirrors the Go `addon.Addon`
/// interface so the agent consumes Go and Rust add-ons identically.
///
/// Implementations are shared (`Arc`) across concurrent gRPC calls, so methods
/// take `&self`. Use interior mutability (e.g. a `Mutex`) for configuration that
/// must survive across `Configure`.
#[async_trait]
pub trait Addon: Send + Sync + 'static {
    /// Reports the add-on's stable identity, version, and advertised capabilities.
    async fn info(&self) -> anyhow::Result<Info>;

    /// Applies operator-selected configuration (already validated by the control
    /// plane against the add-on's `config.schema.json`) and returns a stable hash.
    async fn configure(&self, config_json: &[u8]) -> anyhow::Result<ConfigureResult>;

    /// The readiness probe the agent polls; a non-healthy status carries a bounded
    /// degradation reason.
    async fn health(&self) -> anyhow::Result<Health>;

    /// Called when the host asks the plugin process to terminate. Add-ons with
    /// long-lived stream tasks should close/abort them here so tonic's graceful
    /// shutdown is not held open by in-flight RPCs.
    async fn shutdown(&self) -> anyhow::Result<()> {
        Ok(())
    }

    /// Optional native telemetry stream. Add-ons that advertise
    /// [`CAPABILITY_NATIVE_TELEMETRY_V1`] should override this method and return
    /// bounded telemetry batches. The default empty stream keeps legacy add-ons
    /// source-compatible.
    fn stream_telemetry(&self) -> TelemetryStream {
        Box::pin(tokio_stream::empty())
    }

    /// Optional generic command handler for package-declared producer schedules
    /// and run-now actions. Add-ons that declare schedules using
    /// `addon.run_command` should override this method. The default keeps older
    /// Rust add-ons source-compatible and lets the host report a bounded
    /// unavailable result instead of failing the gRPC method.
    async fn run_command(&self, _request: CommandRequest) -> anyhow::Result<CommandResult> {
        Ok(CommandResult {
            success: false,
            message: "addon command handler unavailable".to_owned(),
            payload_json: Vec::new(),
            metadata: Default::default(),
        })
    }

    /// Optional acked OTLP relay stream (`AddonService.RelayOtlp`). Add-ons
    /// that advertise [`CAPABILITY_OTLP_RELAY_V1`] should override this
    /// method: emit `OtlpRelayFrame`s with persistent monotonic `relay_id`s
    /// from the durable spool, and release spooled frames as the cumulative
    /// ack watermarks arrive on `acks`. The agent (the RPC client) acks a
    /// frame only after the agent-gateway accepted it inside a
    /// GatewayServiceStatus envelope with source == "otlp-relay", so unacked
    /// frames must be re-sent (original `relay_id`s) after a reconnect.
    ///
    /// The default rejects the call with UNIMPLEMENTED so add-ons without the
    /// capability fail loudly instead of silently dropping an acked relay.
    //
    // tonic::Status is the natural error type at this gRPC seam (the server
    // adapter forwards it verbatim); its size is tonic's concern, not ours.
    #[allow(clippy::result_large_err)]
    fn relay_otlp(&self, _acks: OtlpRelayAckStream) -> Result<OtlpRelayStream, tonic::Status> {
        Err(tonic::Status::unimplemented(
            "add-on does not implement otlp-relay:v1",
        ))
    }

    /// Optional local metric feed (`AddonService.StreamMetricFeed`). Add-ons that
    /// advertise [`CAPABILITY_METRIC_FEED_V1`] should override this: consume the
    /// agent's locally collected `MetricFeedFrame`s (each an encoded
    /// `serviceradar.metric.v1.MetricBatch`), analyze them at the edge, and
    /// return a stream of cumulative [`pb::MetricFeedAck`] watermarks so the
    /// agent can bound in-flight frames. The default rejects the call with
    /// UNIMPLEMENTED so add-ons without the capability fail loudly.
    #[allow(clippy::result_large_err)]
    fn stream_metric_feed(
        &self,
        _frames: MetricFeedStream,
    ) -> Result<MetricFeedAckStream, tonic::Status> {
        Err(tonic::Status::unimplemented(
            "add-on does not implement metric-feed:v1",
        ))
    }

    /// Optional media digest feed (`AddonService.StreamMediaDigests`). Add-ons
    /// that advertise [`CAPABILITY_MEDIA_DIGEST_FEED_V1`] should override this:
    /// consume `MediaDigestFrame`s (sr-au-v1 digests plus `GAP` and session
    /// entries, never media bytes) and return cumulative
    /// [`pb::MediaDigestAck`] watermarks. The default rejects the call with
    /// UNIMPLEMENTED.
    #[allow(clippy::result_large_err)]
    fn stream_media_digests(
        &self,
        _frames: MediaDigestStream,
    ) -> Result<MediaDigestAckStream, tonic::Status> {
        Err(tonic::Status::unimplemented(
            "add-on does not implement media-digest-feed:v1",
        ))
    }

    /// Optional record relay (`AddonService.RelayRecords`). Add-ons that
    /// advertise [`CAPABILITY_RECORD_RELAY_V1`] should override this: emit
    /// `AddonRecordFrame`s from a durable spool with persistent monotonic `seq`
    /// values, release them as the cumulative watermarks on `acks` arrive, and
    /// re-send every unacked frame (original `seq`) on the next call. The server
    /// adapter ends the stream with INVALID_ARGUMENT on a frame with a zero
    /// `seq`, an empty payload, a payload over
    /// [`MAX_ADDON_RECORD_PAYLOAD_BYTES`], or a `seq` not above the previous
    /// frame's. The default rejects the call with UNIMPLEMENTED.
    #[allow(clippy::result_large_err)]
    fn relay_records(
        &self,
        _acks: RecordRelayAckStream,
    ) -> Result<RecordRelayStream, tonic::Status> {
        Err(tonic::Status::unimplemented(
            "add-on does not implement record-relay:v1",
        ))
    }

    /// Optional record returns (`AddonService.StreamRecordReturns`). Add-ons
    /// that advertise [`CAPABILITY_RECORD_RETURN_V1`] should override this:
    /// consume `RecordReturnFrame`s addressed to this instance and emit one
    /// [`pb::RecordReturnAck`] per `return_id` once the return is durably
    /// accepted. Delivery is at least once, so a repeated `return_id` must be
    /// tolerated. The default rejects the call with UNIMPLEMENTED.
    #[allow(clippy::result_large_err)]
    fn stream_record_returns(
        &self,
        _frames: RecordReturnStream,
    ) -> Result<RecordReturnAckStream, tonic::Status> {
        Err(tonic::Status::unimplemented(
            "add-on does not implement record-return:v1",
        ))
    }
}

#[cfg(test)]
mod tests;
