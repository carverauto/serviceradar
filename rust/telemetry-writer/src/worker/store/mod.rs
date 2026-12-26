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

//! Telemetry store adapters behind the [`TableStore`] trait: StarRocks Stream
//! Load (delimited CSV) and CNPG binary `COPY`.

mod cnpg;

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use bytes::Bytes;
use serviceradar_starrocks_load::{
    LoadBody, LoadError, LoadErrorClass, LoadFormat, LoadOptions, LoadOutcome, StreamLoadClient,
    StreamLoadConfig, deterministic_label,
};
use sha2::{Digest, Sha256};
use tokio::net::TcpStream;

pub use cnpg::CnpgStore;

use crate::arena::{CSV_COLUMN_SEP, CSV_ROW_DELIM, SinkFormat};
use crate::tables::TableId;

/// Why a load did not commit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StoreFailure {
    /// The store is saturated; back off and lower load concurrency.
    Overload(String),
    /// The store is unreachable or restarting; retry the same body.
    Transient(String),
    /// The store rejected the body's data; bisect to isolate the messages.
    Data(String),
}

impl StoreFailure {
    pub fn class(&self) -> LoadErrorClass {
        match self {
            Self::Overload(_) => LoadErrorClass::Overload,
            Self::Transient(_) => LoadErrorClass::Transient,
            Self::Data(_) => LoadErrorClass::DataError,
        }
    }

    pub fn message(&self) -> &str {
        match self {
            Self::Overload(m) | Self::Transient(m) | Self::Data(m) => m,
        }
    }
}

/// A per-worker telemetry store. Implementations are used from one thread only.
#[allow(async_fn_in_trait)]
pub trait TableStore {
    /// Durably stores a complete body of `rows` rows for `table`; returns rows written.
    async fn store(
        &mut self,
        table: TableId,
        body: Bytes,
        rows: usize,
    ) -> Result<u64, StoreFailure>;

    /// Returns `true` when the store accepts connections.
    async fn probe(&mut self) -> bool;
}

/// The worker's active store, selected by configuration.
#[allow(clippy::large_enum_variant)]
pub enum WorkerStore {
    StarRocks(StarRocksStore),
    Cnpg(CnpgStore),
}

impl TableStore for WorkerStore {
    async fn store(
        &mut self,
        table: TableId,
        body: Bytes,
        rows: usize,
    ) -> Result<u64, StoreFailure> {
        match self {
            Self::StarRocks(s) => s.store(table, body, rows).await,
            Self::Cnpg(s) => s.store(table, body, rows).await,
        }
    }

    async fn probe(&mut self) -> bool {
        match self {
            Self::StarRocks(s) => s.probe().await,
            Self::Cnpg(s) => s.probe().await,
        }
    }
}

/// Shared per-worker store handle allowing bounded concurrent loads on a `LocalSet`.
#[derive(Clone)]
#[allow(clippy::large_enum_variant)]
pub(crate) enum StoreHandle {
    StarRocks(Rc<StarRocksStore>),
    Cnpg {
        config: crate::worker::config::CnpgConfig,
        idle: Rc<RefCell<Vec<CnpgStore>>>,
    },
}

impl StoreHandle {
    pub(crate) fn from_worker_store(store: WorkerStore) -> Self {
        match store {
            WorkerStore::StarRocks(s) => Self::StarRocks(Rc::new(s)),
            WorkerStore::Cnpg(s) => Self::Cnpg {
                config: s.config().clone(),
                idle: Rc::new(RefCell::new(vec![s])),
            },
        }
    }

    pub(crate) async fn store(
        &self,
        table: TableId,
        body: Bytes,
        rows: usize,
    ) -> Result<u64, StoreFailure> {
        match self {
            Self::StarRocks(s) => s.store_shared(table, body, rows).await,
            Self::Cnpg { config, idle } => {
                let mut conn = match idle.borrow_mut().pop() {
                    Some(c) => c,
                    None => CnpgStore::new(config.clone())
                        .map_err(|err| StoreFailure::Transient(format!("{err:#}")))?,
                };
                let res = conn.store(table, body, rows).await;
                idle.borrow_mut().push(conn);
                res
            }
        }
    }

    pub(crate) async fn probe(&self) -> bool {
        match self {
            Self::StarRocks(s) => s.probe_shared().await,
            Self::Cnpg { config, idle } => {
                let mut conn = match idle.borrow_mut().pop() {
                    Some(c) => c,
                    None => match CnpgStore::new(config.clone()) {
                        Ok(c) => c,
                        Err(_) => return false,
                    },
                };
                let ok = conn.probe().await;
                idle.borrow_mut().push(conn);
                ok
            }
        }
    }
}

/// StarRocks Stream Load adapter (delimited CSV is the sole production format).
pub struct StarRocksStore {
    pub(crate) trace_gate: Option<tokio::sync::Mutex<Box<CnpgStore>>>,
    client: StreamLoadClient,
    fe_authority: String,
    columns: Vec<LoadOptions>,
}

impl StarRocksStore {
    /// Creates a StarRocks Stream Load store. Production loads always use delimited CSV.
    pub fn new(config: StreamLoadConfig, _format: SinkFormat) -> Result<Self, LoadError> {
        let fe_authority = authority_of(&config.fe_url);
        let client = StreamLoadClient::new(config)?;
        let columns = TableId::ALL
            .iter()
            .map(|table| LoadOptions {
                partial_update: *table == TableId::FlowAttributionUpdate,
                merge_condition: matches!(table, TableId::OcsfNetworkActivity | TableId::FlowAttributionUpdate)
                    .then(|| "attribution_version".to_owned()),
                columns: Some(
                    table
                        .starrocks_columns()
                        .iter()
                        .map(|c| (*c).to_owned())
                        .collect(),
                ),
                ..LoadOptions::default()
            })
            .collect();
        Ok(Self {
            client,
            trace_gate: None,
            fe_authority,
            columns,
        })
    }

    fn options(&self, table: TableId) -> &LoadOptions {
        &self.columns[table.index()]
    }

    pub(super) fn load_format(&self) -> LoadFormat {
        LoadFormat::Csv {
            column_separator: char::from(CSV_COLUMN_SEP).to_string(),
            row_delimiter: char::from(CSV_ROW_DELIM).to_string(),
        }
    }

    /// Executes a Stream Load using `&self` so multiple table loads can run concurrently.
    pub async fn store_shared(
        &self,
        table: TableId,
        body: Bytes,
        rows: usize,
    ) -> Result<u64, StoreFailure> {
        let name = table.starrocks_table_name();
        let digest = hex::encode(Sha256::digest(&body));
        let load = LoadBody {
            raw_len: body.len(),
            bytes: body,
            label: deterministic_label(name, name, &digest),
            row_count: rows,
            format: self.load_format(),
            gzip: false,
        };
        self.load(table, load, self.options(table)).await
    }

    pub(super) async fn load(
        &self,
        table: TableId,
        load: LoadBody,
        opts: &LoadOptions,
    ) -> Result<u64, StoreFailure> {
        let mut guard;
        let _trace_lock = if table == TableId::OtelTraces {
            guard = self.trace_gate.as_ref().ok_or_else(||
                StoreFailure::Transient("trace write gate requires CNPG".into()))?.lock().await;
            Some(guard.connect().await?.try_shared_lock(7_203_950_116).await
                .map_err(|err| StoreFailure::Transient(err.to_string()))?
                .ok_or_else(|| StoreFailure::Transient("trace migration paused writes".into()))?)
        } else {
            None
        };
        match self.client.load(table.starrocks_table_name(), &load, opts).await {
            Ok(LoadOutcome::Committed { loaded_rows, .. }) => Ok(loaded_rows),
            Ok(LoadOutcome::DataRejected { message, .. }) => Err(StoreFailure::Data(message)),
            Err(err) => Err(match err.class() {
                LoadErrorClass::Overload => StoreFailure::Overload(err.to_string()),
                LoadErrorClass::Transient => StoreFailure::Transient(err.to_string()),
                LoadErrorClass::DataError => StoreFailure::Data(err.to_string()),
            }),
        }
    }

    /// Checks whether the StarRocks FE accepts TCP connections.
    pub async fn probe_shared(&self) -> bool {
        if let Some(gate) = &self.trace_gate {
            let probe = async {
                let mut store = gate.lock().await;
                let Ok(client) = store.connect().await else { return false };
                matches!(client.try_shared_lock(7_203_950_116).await, Ok(Some(_)))
            };
            if !matches!(tokio::time::timeout(Duration::from_secs(3), probe).await, Ok(true)) {
                return false;
            }
        }
        matches!(
            tokio::time::timeout(
                Duration::from_secs(3),
                TcpStream::connect(&self.fe_authority)
            )
            .await,
            Ok(Ok(_))
        )
    }
}

impl TableStore for StarRocksStore {
    async fn store(
        &mut self,
        table: TableId,
        body: Bytes,
        rows: usize,
    ) -> Result<u64, StoreFailure> {
        self.store_shared(table, body, rows).await
    }

    async fn probe(&mut self) -> bool {
        self.probe_shared().await
    }
}

fn authority_of(url: &str) -> String {
    let trimmed = url.trim();
    let (default_port, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        (443, r)
    } else {
        (80, trimmed.strip_prefix("http://").unwrap_or(trimmed))
    };
    let host_port = rest.split('/').next().unwrap_or(rest);
    let has_port = host_port
        .rsplit_once(':')
        .is_some_and(|(_, p)| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()));
    if has_port {
        host_port.to_owned()
    } else {
        format!("{host_port}:{default_port}")
    }
}

#[cfg(test)]
mod tests {
    use super::authority_of;

    #[test]
    fn fe_authority_defaults_the_port_by_scheme() {
        assert_eq!(
            authority_of("http://starrocks-fe.example.com:8030/"),
            "starrocks-fe.example.com:8030"
        );
        assert_eq!(authority_of("https://fe.example.com"), "fe.example.com:443");
        assert_eq!(authority_of("http://192.0.2.10"), "192.0.2.10:80");
    }
}
