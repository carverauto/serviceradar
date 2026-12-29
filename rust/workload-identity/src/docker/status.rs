//! Explicit Docker status mode. The daemon owns the socket. Only this narrow
//! projection crosses the existing workload identity spool boundary.

use super::{docker_read, stats};
use crate::{CriContainerLookup, MetadataConfidence, RuntimeSource, WorkloadIdentity};
use anyhow::{Result, bail, ensure};
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path, time::Duration};

const MAX_LIST_BYTES: u64 = 8 * 1024 * 1024;
const MAX_DETAIL_BYTES: u64 = 1024 * 1024;
const MAX_CONTAINERS: usize = 1024;

#[derive(Deserialize)]
struct ContainerId {
    #[serde(rename = "Id")]
    id: String,
}

#[derive(Deserialize, Default)]
struct Compose {
    #[serde(rename = "com.docker.compose.project")]
    project: Option<String>,
    #[serde(rename = "com.docker.compose.service")]
    service: Option<String>,
    #[serde(rename = "com.docker.compose.oneoff")]
    oneoff: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Config {
    labels: Option<Compose>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct State {
    status: String,
    started_at: Option<String>,
    health: Option<Health>,
    exit_code: Option<i32>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Health {
    status: String,
}

/// Decode only identity and structured status fields. Ignore command lines,
/// paths, environment, arbitrary labels and health check output.
#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
pub struct ContainerStatus {
    id: String,
    name: String,
    state: State,
    config: Option<Config>,
    restart_count: Option<u64>,
}

fn valid_id(id: &str) -> bool {
    id.len() == 64 && id.bytes().all(|c| c.is_ascii_hexdigit())
}

fn safe_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 255
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}

impl ContainerStatus {
    pub fn into_lookup(self) -> Result<CriContainerLookup> {
        let name = self.name.strip_prefix('/').unwrap_or(&self.name);
        ensure!(
            valid_id(&self.id) && safe_name(name),
            "invalid Docker workload identity"
        );
        let mut labels = BTreeMap::new();
        if let Some(c) = self.config.and_then(|c| c.labels)
            && let (Some(project), Some(service)) = (c.project, c.service)
            && safe_name(&project)
            && safe_name(&service)
        {
            labels.insert("com.docker.compose.project".to_owned(), project);
            labels.insert("com.docker.compose.service".to_owned(), service);
            if let Some(v) = c
                .oneoff
                .and_then(|v| v.to_ascii_lowercase().parse::<bool>().ok())
            {
                labels.insert("com.docker.compose.oneoff".to_owned(), v.to_string());
            }
        }
        let status = match self.state.status.as_str() {
            s @ ("running" | "paused" | "restarting" | "exited" | "created" | "dead"
            | "removing") => s,
            _ => "unknown",
        };
        // Docker can retain the last health check across a stop.
        let health = match (
            status,
            self.state.health.as_ref().map(|h| h.status.as_str()),
        ) {
            ("running", Some(h @ ("starting" | "healthy" | "unhealthy"))) => h,
            _ => "unknown",
        };
        let mut annotations = BTreeMap::from([
            ("docker.state".to_owned(), status.to_owned()),
            ("docker.health".to_owned(), health.to_owned()),
        ]);
        if let Some(count) = self.restart_count {
            annotations.insert("docker.restart_count".to_owned(), count.to_string());
        }
        if matches!(status, "exited" | "dead")
            && let Some(code) = self.state.exit_code
        {
            annotations.insert("docker.exit_code".to_owned(), code.to_string());
        }
        Ok(CriContainerLookup {
            container_id: self.id.clone(),
            identity: WorkloadIdentity {
                container_id: Some(self.id),
                container_name: Some(name.to_owned()),
                labels,
                annotations,
                runtime_source: RuntimeSource::Docker,
                confidence: MetadataConfidence::High,
                ..Default::default()
            },
        })
    }
}

pub struct Collection {
    pub identities: Vec<CriContainerLookup>,
    pub degradation: Option<&'static str>,
    pub stats: stats::Poll,
}

/// A failed list or a timeout leaves the last published snapshot intact.
/// A disappearing container marks a partial result, never an inferred stop.
pub async fn collect(socket: &Path, requested: usize) -> Result<Collection> {
    match tokio::time::timeout(Duration::from_secs(30), collect_bounded(socket, requested)).await {
        Ok(result) => result,
        Err(_) => bail!("Docker status collection timed out"),
    }
}

async fn inspect(socket: &Path, id: &str) -> Result<ContainerStatus> {
    docker_read(socket, &format!("/containers/{id}/json"), MAX_DETAIL_BYTES).await
}

pub(super) async fn running_start(socket: &Path, id: &str) -> Result<Option<String>> {
    let row = inspect(socket, id).await?;
    if row.id != id || row.state.status != "running" {
        return Ok(None);
    }
    Ok(row.state.started_at)
}

async fn collect_bounded(socket: &Path, requested: usize) -> Result<Collection> {
    let limit = requested.min(MAX_CONTAINERS);
    ensure!(limit > 0, "max_identities must be positive");
    let ids: Vec<ContainerId> = docker_read(socket, "/containers/json?all=true", MAX_LIST_BYTES)
        .await
        .map_err(|_| anyhow::anyhow!("Docker status list unavailable"))?;
    let mut degradation = (ids.len() > limit).then_some("identity_limit_truncated");
    let mut identities = Vec::with_capacity(ids.len().min(limit));
    let mut stats = stats::Poll::new(socket);
    let listed = ids.len();
    for item in ids.into_iter().take(limit) {
        ensure!(valid_id(&item.id), "invalid Docker container id");
        let detail = inspect(socket, &item.id).await;
        match detail.and_then(|mut row| {
            ensure!(row.id == item.id, "mismatched Docker container identity");
            let started_at = row.state.started_at.take();
            let lookup = row.into_lookup()?;
            stats.track(&lookup, started_at.as_deref());
            Ok(lookup)
        }) {
            Ok(row) => identities.push(row),
            Err(_) => degradation = Some("docker_status_incomplete"),
        }
    }
    ensure!(
        listed == 0 || !identities.is_empty(),
        "no usable Docker status records"
    );
    Ok(Collection {
        identities,
        degradation,
        stats,
    })
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
