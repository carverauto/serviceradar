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

use std::collections::BTreeMap;
use std::net::IpAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use addon_sdk::pb;
use addon_sdk::{
    Addon, CAPABILITY_NATIVE_TELEMETRY_V1, ConfigureResult, Health, HealthStatus, Info,
    SignalSchemaRef, TelemetryBatchBuilder, TelemetryStream, attach_signal_schema_ref,
    ocsf_event_record,
};
use anyhow::{Context, Result};
use async_trait::async_trait;
use prost::Message;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};
use tokio::io::AsyncReadExt;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, broadcast};
use tokio_stream::StreamExt as _;
use tokio_stream::wrappers::BroadcastStream;

mod mapping;
use mapping::map_message_to_record;

pub mod dnsmessage {
    include!(concat!(env!("OUT_DIR"), "/_.rs"));
}

const ADDON_ID: &str = "powerdns";
const ADDON_VERSION: &str = "0.1.21";
const SOURCE_TYPE: &str = "powerdns";
const DNS_ACTIVITY_SCHEMA_ID: &str = "com.carverauto.powerdns.dns_activity";
const DNS_ACTIVITY_SCHEMA_VERSION: &str = "1.0.0";
const DNS_ACTIVITY_DISPLAY_CONTRACT_ID: &str = "com.carverauto.powerdns.dns_activity.display";
const DNS_ACTIVITY_DISPLAY_CONTRACT_VERSION: &str = "1.1.0";
const DNS_ACTIVITY_DISPLAY_CONTRACT_PATH: &str = "display/dns_activity.display.json";
const DEFAULT_LISTEN_ADDR: &str = "127.0.0.1:6000";
const DEFAULT_SOURCE_INSTANCE: &str = "powerdns";
const DEFAULT_BATCH_QUEUE_SIZE: usize = 1024;
const PRODUCER_CONNECT_GRACE: Duration = Duration::from_secs(60);

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(default)]
pub struct Config {
    pub enabled: bool,
    pub listen_addr: String,
    pub source_instance: String,
    pub rpz_only: bool,
    pub batch_queue_size: usize,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            enabled: true,
            listen_addr: DEFAULT_LISTEN_ADDR.to_owned(),
            source_instance: DEFAULT_SOURCE_INSTANCE.to_owned(),
            rpz_only: true,
            batch_queue_size: DEFAULT_BATCH_QUEUE_SIZE,
        }
    }
}

#[derive(Clone, Debug, Default)]
struct Counters {
    received: u64,
    filtered: u64,
    emitted: u64,
    dropped: u64,
    decode_failures: u64,
    listener_errors: u64,
}

#[derive(Debug, Default)]
struct Degradations {
    listener: Option<String>,
    producer: Option<String>,
    telemetry: Option<String>,
}

impl Degradations {
    fn reason(&self) -> Option<&str> {
        self.listener
            .as_deref()
            .or(self.telemetry.as_deref())
            .or(self.producer.as_deref())
    }
}

#[derive(Debug)]
struct State {
    config: Config,
    config_hash: String,
    listener: Option<tokio::task::JoinHandle<()>>,
    counters: Counters,
    degradations: Degradations,
    generation: u64,
    configured_at: Instant,
    last_producer_activity_at: Option<Instant>,
    active_producer_connections: u64,
}

#[derive(Clone)]
pub struct PowerDnsAddon {
    telemetry_tx: broadcast::Sender<pb::TelemetryBatch>,
    state: Arc<Mutex<State>>,
}

impl Default for PowerDnsAddon {
    fn default() -> Self {
        let config = Config::default();
        let (telemetry_tx, _) = broadcast::channel(config.batch_queue_size);
        Self {
            telemetry_tx,
            state: Arc::new(Mutex::new(State {
                config,
                config_hash: String::new(),
                listener: None,
                counters: Counters::default(),
                degradations: Degradations::default(),
                generation: 0,
                configured_at: Instant::now(),
                last_producer_activity_at: None,
                active_producer_connections: 0,
            })),
        }
    }
}

#[async_trait]
impl Addon for PowerDnsAddon {
    async fn info(&self) -> Result<Info> {
        Ok(Info {
            id: ADDON_ID.to_owned(),
            version: ADDON_VERSION.to_owned(),
            capabilities: vec![CAPABILITY_NATIVE_TELEMETRY_V1.to_owned()],
        })
    }

    async fn configure(&self, config_json: &[u8]) -> Result<ConfigureResult> {
        let config = if config_json.is_empty() {
            Config::default()
        } else {
            serde_json::from_slice(config_json).context("parse powerdns add-on config")?
        };

        let config_hash = hash_config(&config)?;
        let mut state = self.state.lock().await;
        if let Some(handle) = state.listener.take() {
            handle.abort();
        }

        state.config = config.clone();
        state.config_hash = config_hash.clone();
        state.degradations = Degradations::default();
        state.generation = state.generation.wrapping_add(1);
        state.configured_at = Instant::now();
        state.last_producer_activity_at = None;
        state.active_producer_connections = 0;
        let generation = state.generation;

        if config.enabled {
            state.listener = Some(spawn_listener(
                config,
                self.telemetry_tx.clone(),
                Arc::clone(&self.state),
                generation,
            ));
        }

        Ok(ConfigureResult {
            config_hash,
            accepted: true,
            error: String::new(),
        })
    }

    async fn health(&self) -> Result<Health> {
        let state = self.state.lock().await;
        let (status, degradation_reason) = health_status(&state, Instant::now());

        Ok(Health {
            status,
            version: ADDON_VERSION.to_owned(),
            degradation_reason,
            details: Default::default(),
        })
    }

    fn stream_telemetry(&self) -> TelemetryStream {
        let stream =
            BroadcastStream::new(self.telemetry_tx.subscribe()).filter_map(|item| match item {
                Ok(batch) => Some(Ok(batch)),
                Err(tokio_stream::wrappers::errors::BroadcastStreamRecvError::Lagged(skipped)) => {
                    Some(Err(tonic::Status::resource_exhausted(format!(
                        "powerdns telemetry receiver lagged by {skipped} batches"
                    ))))
                }
            });

        Box::pin(stream)
    }
}

fn spawn_listener(
    config: Config,
    telemetry_tx: broadcast::Sender<pb::TelemetryBatch>,
    state: Arc<Mutex<State>>,
    generation: u64,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        if let Err(err) = run_listener(config, telemetry_tx, Arc::clone(&state), generation).await {
            let mut state = state.lock().await;
            if state.generation == generation {
                state.counters.listener_errors = state.counters.listener_errors.saturating_add(1);
                state.degradations.listener = Some(err.to_string());
            }
        }
    })
}

async fn run_listener(
    config: Config,
    telemetry_tx: broadcast::Sender<pb::TelemetryBatch>,
    state: Arc<Mutex<State>>,
    generation: u64,
) -> Result<()> {
    let listener = TcpListener::bind(&config.listen_addr)
        .await
        .with_context(|| format!("bind PowerDNS protobuf listener {}", config.listen_addr))?;

    loop {
        let (stream, _) = listener.accept().await?;
        {
            let mut state_guard = state.lock().await;
            if !register_producer_connection(&mut state_guard, generation, Instant::now()) {
                return Ok(());
            }
        }

        let config = config.clone();
        let telemetry_tx = telemetry_tx.clone();
        let state = Arc::clone(&state);

        tokio::spawn(async move {
            let result =
                handle_connection(stream, config, telemetry_tx, Arc::clone(&state), generation)
                    .await;

            let mut state_guard = state.lock().await;
            unregister_producer_connection(&mut state_guard, generation, Instant::now());
            if let Err(err) = result
                && state_guard.generation == generation
            {
                state_guard.counters.listener_errors =
                    state_guard.counters.listener_errors.saturating_add(1);
                state_guard.degradations.producer = Some(err.to_string());
            }
        });
    }
}

async fn handle_connection(
    mut stream: TcpStream,
    config: Config,
    telemetry_tx: broadcast::Sender<pb::TelemetryBatch>,
    state: Arc<Mutex<State>>,
    generation: u64,
) -> Result<()> {
    loop {
        let mut length_bytes = [0_u8; 2];
        match stream.read_exact(&mut length_bytes).await {
            Ok(_) => {}
            Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(err) => return Err(err.into()),
        }

        let length = u16::from_be_bytes(length_bytes) as usize;
        if length == 0 {
            continue;
        }

        let mut frame = vec![0_u8; length];
        stream.read_exact(&mut frame).await?;

        let message = match dnsmessage::PbdnsMessage::decode(frame.as_slice()) {
            Ok(message) => message,
            Err(err) => {
                let mut state = state.lock().await;
                if state.generation == generation {
                    state.counters.decode_failures =
                        state.counters.decode_failures.saturating_add(1);
                    state.degradations.producer =
                        Some(format!("decode PowerDNS protobuf frame: {err}"));
                }
                continue;
            }
        };

        let mut state_guard = state.lock().await;
        if state_guard.generation != generation {
            return Ok(());
        }

        state_guard.last_producer_activity_at = Some(Instant::now());
        state_guard.degradations.producer = None;
        state_guard.counters.received = state_guard.counters.received.saturating_add(1);

        let Some(record) = map_message_to_record(&message, &config) else {
            state_guard.counters.filtered = state_guard.counters.filtered.saturating_add(1);
            continue;
        };

        let counters = telemetry_counters(&state_guard.counters, telemetry_tx.receiver_count());
        let batch = TelemetryBatchBuilder::new(SOURCE_TYPE, config.source_instance.clone())
            .source_metadata("listen_addr", config.listen_addr.clone())
            .source_metadata("rpz_only", config.rpz_only.to_string())
            .counters(counters)
            .push_record(record)
            .build();

        match telemetry_tx.send(batch) {
            Ok(_) => {
                state_guard.counters.emitted = state_guard.counters.emitted.saturating_add(1);
                state_guard.degradations.telemetry = None;
            }
            Err(_) => {
                state_guard.counters.dropped = state_guard.counters.dropped.saturating_add(1);
                state_guard.degradations.telemetry =
                    Some("no active telemetry receiver".to_owned());
            }
        }
    }
}

fn register_producer_connection(state: &mut State, generation: u64, now: Instant) -> bool {
    if state.generation != generation {
        return false;
    }

    state.active_producer_connections = state.active_producer_connections.saturating_add(1);
    state.last_producer_activity_at = Some(now);
    state.degradations.producer = None;
    true
}

fn unregister_producer_connection(state: &mut State, generation: u64, now: Instant) {
    if state.generation == generation {
        state.active_producer_connections = state.active_producer_connections.saturating_sub(1);
        if state.active_producer_connections == 0 {
            state.last_producer_activity_at = Some(now);
        }
    }
}

fn health_status(state: &State, now: Instant) -> (HealthStatus, String) {
    if !state.config.enabled {
        return (HealthStatus::Healthy, String::new());
    }

    if let Some(reason) = state.degradations.reason() {
        return (HealthStatus::Degraded, reason.to_owned());
    }

    if state.active_producer_connections > 0 {
        return (HealthStatus::Healthy, String::new());
    }

    let disconnected_since = state
        .last_producer_activity_at
        .unwrap_or(state.configured_at);
    if now.saturating_duration_since(disconnected_since) < PRODUCER_CONNECT_GRACE {
        return (HealthStatus::Healthy, String::new());
    }

    (
        HealthStatus::Degraded,
        format!(
            "no PowerDNS Recursor protobuf producer connected to {} for {}s; configure logging.protobuf_servers",
            state.config.listen_addr,
            PRODUCER_CONNECT_GRACE.as_secs()
        ),
    )
}

fn telemetry_counters(counters: &Counters, receiver_count: usize) -> pb::TelemetryCounters {
    pb::TelemetryCounters {
        received: counters.received,
        filtered: counters.filtered,
        emitted: counters.emitted,
        dropped: counters.dropped,
        queue_depth: receiver_count as u64,
    }
}

fn now_unix_nano_i64() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or_default()
}

fn hash_config(config: &Config) -> Result<String> {
    let bytes = serde_json::to_vec(config)?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

#[cfg(test)]
mod tests;
