//! Keeps the collector's active ruleset in step with the store core publishes
//! it to: the NATS rule bucket ([`NatsBucket`]) or, for one more release,
//! datasvc ([`Datasvc`]).
//!
//! One task per collector follows one key. Each time it connects it fetches
//! the bundle, then watches for later ones. The watch carries no replay
//! position, so whenever it ends the task reconnects and fetches again rather
//! than assuming it saw every update. Every document goes through
//! [`ActiveRules::offer`], which activates only a whole valid bundle, so a bad
//! update, a deleted key or an unreachable store leaves the last good
//! ruleset in place and shows up in its status. No record waits on the store.

use crate::config::NatsRulesConfig;
use async_nats::ConnectOptions;
use async_nats::jetstream::{self, kv};
use futures::StreamExt;
use log::{info, warn};
use serviceradar_cert_policy::nats::{self, Guard};
use serviceradar_zen_normalize::{ActiveRules, RulesStatus};
use std::future::Future;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

/// How long one connect, fetch or watch request may take.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
const FIRST_RETRY: Duration = Duration::from_secs(1);
const LONGEST_RETRY: Duration = Duration::from_secs(30);

/// Opens connections to the store the bundle is published in.
pub trait Connector: Send + Sync + 'static {
    type Session: Session;
    /// Names the store in status messages.
    fn name(&self) -> String;
    fn connect(&self) -> impl Future<Output = Result<Self::Session, String>> + Send;
}

/// One connection to the store.
pub trait Session: Send {
    /// The key's value now, or `None` when nothing is published.
    fn get(&mut self, key: &str) -> impl Future<Output = Result<Option<Vec<u8>>, String>> + Send;
    fn watch(&mut self, key: &str) -> impl Future<Output = Result<(), String>> + Send;
    /// The next value the watch delivers. Empty means the key was deleted;
    /// `None` means the watch ended.
    fn next(&mut self) -> impl Future<Output = Result<Option<Vec<u8>>, String>> + Send;
}

/// Follows the bundle for `rules` until the task is dropped.
pub async fn follow<C: Connector>(connector: C, rules: Arc<ActiveRules>) {
    let key = rules.key();
    let mut reported = rules.status();
    let mut retry = FIRST_RETRY;
    loop {
        let connected = tokio::time::Instant::now();
        let problem = session(&connector, &key, &rules, &mut reported).await;
        rules.report_unavailable(problem);
        report(&rules, &mut reported);
        // Only a connection that lasted counts as recovered. One that fetched
        // and then lost its watch at once would otherwise be retried every
        // second for as long as the watch keeps failing.
        if connected.elapsed() >= LONGEST_RETRY {
            retry = FIRST_RETRY;
        }
        tokio::time::sleep(retry).await;
        retry = (retry * 2).min(LONGEST_RETRY);
    }
}

/// Runs one connection until it fails or its watch ends, and says why.
async fn session<C: Connector>(
    connector: &C,
    key: &str,
    rules: &ActiveRules,
    reported: &mut RulesStatus,
) -> String {
    let store = connector.name();
    let mut session = match bounded(&format!("connect to {store}"), connector.connect()).await {
        Ok(session) => session,
        Err(problem) => return problem,
    };
    match bounded("fetch the rule bundle", session.get(key)).await {
        Ok(value) => offer(rules, key, value.as_deref().unwrap_or_default()),
        Err(problem) => return problem,
    }
    report(rules, reported);
    if let Err(problem) = bounded("watch the rule bundle", session.watch(key)).await {
        return problem;
    }
    loop {
        match session.next().await {
            Ok(Some(value)) => offer(rules, key, &value),
            Ok(None) => return format!("{store} ended the rule bundle watch"),
            Err(problem) => return format!("rule bundle watch failed: {problem}"),
        }
        report(rules, reported);
    }
}

async fn bounded<T>(
    action: &str,
    request: impl Future<Output = Result<T, String>>,
) -> Result<T, String> {
    match tokio::time::timeout(REQUEST_TIMEOUT, request).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(problem)) => Err(format!("could not {action}: {problem}")),
        Err(_) => Err(format!("could not {action} within {REQUEST_TIMEOUT:?}")),
    }
}

fn offer(rules: &ActiveRules, key: &str, document: &[u8]) {
    if document.is_empty() {
        rules.report_unavailable(format!("no rule bundle is published at {key}"));
    } else {
        // A rejected document is kept in the status, which `report` logs.
        let _ = rules.offer(document);
    }
}

/// Logs the ruleset status when it changes.
fn report(rules: &ActiveRules, reported: &mut RulesStatus) {
    let status = rules.status();
    if status == *reported {
        return;
    }
    match &status {
        RulesStatus::Current { digest } => info!("Zen ruleset {digest} is active"),
        RulesStatus::Stale { digest, problem } => {
            warn!("Zen ruleset {digest} stays active and may be stale: {problem}")
        }
        RulesStatus::Missing { problem } => warn!(
            "no Zen ruleset is active: {}",
            problem.as_deref().unwrap_or("none has been fetched")
        ),
    }
    *reported = status;
}

/// The datasvc connection the collector reads its bundle over.
pub struct Datasvc(pub kvutil::KvEndpoint);

pub struct DatasvcSession {
    client: kvutil::KvClient,
    watch: Option<kvutil::KvWatch>,
}

impl Connector for Datasvc {
    type Session = DatasvcSession;

    fn name(&self) -> String {
        "datasvc".to_owned()
    }

    async fn connect(&self) -> Result<DatasvcSession, String> {
        let client = kvutil::KvClient::connect(&self.0)
            .await
            .map_err(|error| error.to_string())?;
        Ok(DatasvcSession {
            client,
            watch: None,
        })
    }
}

impl Session for DatasvcSession {
    async fn get(&mut self, key: &str) -> Result<Option<Vec<u8>>, String> {
        self.client
            .get(key)
            .await
            .map_err(|error| error.to_string())
    }

    async fn watch(&mut self, key: &str) -> Result<(), String> {
        let watch = self.client.watch(key).await;
        self.watch = Some(watch.map_err(|error| error.to_string())?);
        Ok(())
    }

    async fn next(&mut self) -> Result<Option<Vec<u8>>, String> {
        match &mut self.watch {
            Some(watch) => watch.next().await.map_err(|error| error.to_string()),
            None => Ok(None),
        }
    }
}

/// The NATS key-value bucket core publishes rule bundles to.
pub struct NatsBucket(pub NatsRulesConfig);

pub struct NatsSession {
    store: kv::Store,
    watch: Option<kv::Watch>,
    // Own the policy watcher for as long as the store or watch can serve a bundle.
    guard: Option<Guard>,
}

fn authorize(guard: Option<&Guard>) -> Result<(), String> {
    if let Some(guard) = guard {
        guard.ensure_authorized().map_err(|e| e.to_string())?;
    }
    Ok(())
}

impl Connector for NatsBucket {
    type Session = NatsSession;

    fn name(&self) -> String {
        format!("NATS bucket {}", self.0.bucket)
    }

    async fn connect(&self) -> Result<NatsSession, String> {
        let config = &self.0;
        // One automatic reconnect. When it fails the client closes, which ends
        // the watch, so `follow` reports the ruleset stale and reconnects with
        // its own backoff; a client left reconnecting on its own would keep a
        // dead watch open, and a dropped one would never stop.
        let mut options = nats::prefer_hybrid_key_exchange(ConnectOptions::new().max_reconnects(1));
        if let Some(creds_file) = &config.creds_file {
            options = options
                .credentials_file(creds_file)
                .await
                .map_err(|error| format!("could not read {creds_file}: {error}"))?;
        }
        if let Some(tls) = &config.tls {
            if let Some(ca_file) = &tls.ca_file {
                options = options.add_root_certificates(ca_file.into());
            }
            options = options
                .add_client_certificate(tls.cert_file.clone().into(), tls.key_file.clone().into());
        }
        let tls = config.tls.as_ref();
        let (client, guard) = nats::connect(
            options,
            config.url.as_str(),
            tls.and_then(|tls| tls.cert_policy_file.as_deref()),
            tls.and_then(|tls| tls.cert_policy_local_leaf_file.as_deref()),
            tls.and_then(|tls| tls.ca_file.as_deref()).map(Path::new),
            tls.map(|tls| Path::new(&tls.cert_file)),
            tls.map(|tls| Path::new(&tls.key_file)),
        )
        .await
        .map_err(|error| error.to_string())?;
        authorize(guard.as_ref())?;
        let context = match &config.domain {
            Some(domain) => jetstream::with_domain(client, domain),
            None => jetstream::new(client),
        };
        let store = context
            .get_key_value(&config.bucket)
            .await
            .map_err(|error| error.to_string())?;
        Ok(NatsSession {
            store,
            watch: None,
            guard,
        })
    }
}

impl Session for NatsSession {
    async fn get(&mut self, key: &str) -> Result<Option<Vec<u8>>, String> {
        authorize(self.guard.as_ref())?;
        let value = self
            .store
            .get(key)
            .await
            .map_err(|error| error.to_string())?;
        authorize(self.guard.as_ref())?;
        Ok(value.map(|value| value.to_vec()))
    }

    /// Starts with the key's latest entry, so nothing published between the
    /// fetch and the watch is missed.
    async fn watch(&mut self, key: &str) -> Result<(), String> {
        authorize(self.guard.as_ref())?;
        let watch = self.store.watch_with_history(key).await;
        self.watch = Some(watch.map_err(|error| error.to_string())?);
        Ok(())
    }

    async fn next(&mut self) -> Result<Option<Vec<u8>>, String> {
        let Some(watch) = &mut self.watch else {
            return Ok(None);
        };
        authorize(self.guard.as_ref())?;
        let entry = watch.next().await;
        // Do not activate a buffered update after the peer has been revoked.
        authorize(self.guard.as_ref())?;
        match entry {
            None => Ok(None),
            Some(Err(error)) => Err(error.to_string()),
            Some(Ok(entry)) => Ok(Some(match entry.operation {
                kv::Operation::Put => entry.value.to_vec(),
                kv::Operation::Delete | kv::Operation::Purge => Vec::new(),
            })),
        }
    }
}

#[cfg(test)]
mod tests;
