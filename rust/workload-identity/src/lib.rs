//! Node-local workload identity collection and runtime metadata enrichment.

/// Kubernetes CRI runtime API, generated from `//proto/cri/v1.proto` by `build.rs`.
///
/// Generated in-tree rather than taken from the `cri-api` crate: that crate is built against
/// tonic 0.12, so depending on it forced a second gRPC stack (tonic 0.12, tonic-build 0.12,
/// prost-build 0.13, axum 0.7) alongside the workspace's tonic 0.14.
pub mod cri {
    pub mod v1 {
        tonic::include_proto!("runtime.v1");
    }
}

use std::{
    collections::{BTreeMap, HashMap},
    fs,
    future::Future,
    path::{Path, PathBuf},
    sync::{Arc, RwLock},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use serde::Serialize;
#[cfg(unix)]
use std::os::unix::fs::FileTypeExt;

mod cgroup;
pub use cgroup::parse_cgroup_identity;
#[cfg(unix)]
mod cri_runtime;
#[cfg(unix)]
pub use cri_runtime::CriRuntimeClient;
#[cfg(unix)]
pub mod docker;
#[cfg(unix)]
pub use docker::DockerRuntimeClient;
const DEFAULT_CRI_REFRESH_INTERVAL: Duration = Duration::from_secs(60);

const COMMON_CRI_ENDPOINTS: &[&str] = &[
    "/run/k3s/containerd/containerd.sock",
    "/run/containerd/containerd.sock",
    "/var/run/containerd/containerd.sock",
    "/var/run/crio/crio.sock",
];

const COMMON_DOCKER_ENDPOINTS: &[&str] = &["/var/run/docker.sock", "/run/docker.sock"];

const CRI_CONFIG_FILES: &[&str] = &[
    "/etc/crictl.yaml",
    "/var/lib/rancher/k3s/agent/etc/crictl.yaml",
];

/// Wall-clock time for inventory and resource snapshots, or zero before the epoch.
pub fn now_unix_nano() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Default)]
pub enum RuntimeSource {
    #[default]
    Containerd,
    Crio,
    Docker,
}

impl RuntimeSource {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Containerd => "containerd",
            Self::Crio => "crio",
            Self::Docker => "docker",
        }
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize)]
pub struct CgroupIdentity {
    pub pod_uid: Option<String>,
    pub container_id: Option<String>,
    pub runtime_source: Option<RuntimeSource>,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize)]
pub enum MetadataConfidence {
    #[default]
    Unknown,
    High,
    Degraded,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize)]
pub struct WorkloadIdentity {
    pub pod_sandbox_id: Option<String>,
    pub pod_name: Option<String>,
    pub pod_namespace: Option<String>,
    pub pod_uid: Option<String>,
    pub container_id: Option<String>,
    pub container_name: Option<String>,
    pub image: Option<String>,
    pub image_ref: Option<String>,
    pub runtime_pid: Option<u32>,
    pub cgroup_path: Option<String>,
    pub labels: BTreeMap<String, String>,
    pub annotations: BTreeMap<String, String>,
    pub runtime_source: RuntimeSource,
    pub confidence: MetadataConfidence,
    pub degradation_reason: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct CriContainerLookup {
    pub container_id: String,
    pub identity: WorkloadIdentity,
}

#[derive(Clone, Debug, Default)]
pub struct WorkloadIdentityCache {
    identities: Arc<RwLock<HashMap<String, WorkloadIdentity>>>,
}

impl WorkloadIdentityCache {
    pub fn lookup(&self, container_id: &str) -> Option<WorkloadIdentity> {
        self.identities
            .read()
            .ok()
            .and_then(|identities| identities.get(container_id).cloned())
    }

    fn replace_all(&self, identities: Vec<CriContainerLookup>) {
        let Ok(mut cache) = self.identities.write() else {
            return;
        };

        cache.clear();
        cache.extend(
            identities
                .into_iter()
                .filter(|lookup| !lookup.container_id.is_empty())
                .map(|lookup| (lookup.container_id, lookup.identity)),
        );
    }

    pub fn len(&self) -> usize {
        self.identities
            .read()
            .map_or(0, |identities| identities.len())
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

pub type SharedWorkloadIdentityCache = WorkloadIdentityCache;

#[cfg(unix)]
pub struct WorkloadIdentityRuntime {
    cache: SharedWorkloadIdentityCache,
    task: tokio::task::JoinHandle<()>,
}

#[cfg(unix)]
impl WorkloadIdentityRuntime {
    pub fn start_cri(
        root: PathBuf,
        explicit_endpoint: Option<PathBuf>,
        refresh_interval: Option<Duration>,
    ) -> Result<Option<Self>> {
        let Some(endpoint) = discover_cri_endpoint(&root, explicit_endpoint.as_deref()) else {
            log::warn!("workload identity CRI enrichment disabled: no CRI endpoint discovered");
            return Ok(None);
        };

        let interval = refresh_interval
            .unwrap_or(DEFAULT_CRI_REFRESH_INTERVAL)
            .max(Duration::from_secs(10));
        let cache = WorkloadIdentityCache::default();
        let handle = tokio::runtime::Handle::try_current()
            .context("workload identity CRI runtime requires a Tokio runtime")?;
        let mut client = tokio::task::block_in_place(|| {
            handle.block_on(async {
                let mut client = CriRuntimeClient::connect(&endpoint).await?;
                refresh_cri_cache(&mut client, &cache).await?;
                Result::<CriRuntimeClient>::Ok(client)
            })
        })?;
        let task_cache = cache.clone();
        let task_endpoint = endpoint.clone();
        let task = tokio::spawn(async move {
            loop {
                tokio::time::sleep(interval).await;

                if let Err(err) = refresh_cri_cache(&mut client, &task_cache).await {
                    log::warn!("workload identity CRI refresh failed: {err:#}");

                    match CriRuntimeClient::connect(&task_endpoint).await {
                        Ok(reconnected) => {
                            client = reconnected;
                        }
                        Err(connect_err) => {
                            log::warn!(
                                "workload identity CRI reconnect failed at {}: {connect_err:#}",
                                task_endpoint.path.display()
                            );
                        }
                    }
                }
            }
        });

        log::info!(
            "workload identity CRI enrichment active at {} with {} cached container(s)",
            endpoint.path.display(),
            cache.len()
        );

        Ok(Some(Self { cache, task }))
    }

    pub fn cache(&self) -> SharedWorkloadIdentityCache {
        self.cache.clone()
    }
}

#[cfg(unix)]
impl Drop for WorkloadIdentityRuntime {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[cfg(unix)]
async fn refresh_cri_cache(
    client: &mut CriRuntimeClient,
    cache: &SharedWorkloadIdentityCache,
) -> Result<()> {
    let identities = client.list_container_identities().await?;
    cache.replace_all(identities);
    Ok(())
}

pub trait CgroupIdentityBackend {
    fn identity_from_cgroup(&self, cgroup_payload: &str) -> CgroupIdentity;
}

#[derive(Clone, Copy, Debug, Default)]
pub struct CgroupParserBackend;

impl CgroupIdentityBackend for CgroupParserBackend {
    fn identity_from_cgroup(&self, cgroup_payload: &str) -> CgroupIdentity {
        parse_cgroup_identity(cgroup_payload)
    }
}

pub trait WorkloadIdentityBackend {
    fn backend_name(&self) -> &'static str;

    fn list_container_identities(
        &mut self,
    ) -> impl Future<Output = Result<Vec<CriContainerLookup>>> + Send + '_;

    fn container_identity<'a>(
        &'a mut self,
        container_id: &'a str,
    ) -> impl Future<Output = Result<Option<WorkloadIdentity>>> + Send + 'a;
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub enum CriEndpointSource {
    Explicit,
    ConfigFile(PathBuf),
    CommonPath,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct CriEndpoint {
    pub path: PathBuf,
    pub source: CriEndpointSource,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub enum DockerEndpointSource {
    Explicit,
    CommonPath,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct DockerEndpoint {
    pub path: PathBuf,
    pub source: DockerEndpointSource,
}

pub fn discover_cri_endpoint(root: &Path, explicit: Option<&Path>) -> Option<CriEndpoint> {
    if let Some(path) = explicit {
        let candidate = rooted_path(root, path);

        if is_socket(&candidate) {
            return Some(CriEndpoint {
                path: path.to_path_buf(),
                source: CriEndpointSource::Explicit,
            });
        }
    }

    for config_file in CRI_CONFIG_FILES {
        let config_path = rooted_path(root, Path::new(config_file));
        let Ok(contents) = fs::read_to_string(&config_path) else {
            continue;
        };

        for endpoint in parse_cri_endpoints_from_config(&contents) {
            let candidate = rooted_path(root, &endpoint);

            if is_socket(&candidate) {
                return Some(CriEndpoint {
                    path: endpoint,
                    source: CriEndpointSource::ConfigFile(PathBuf::from(config_file)),
                });
            }
        }
    }

    COMMON_CRI_ENDPOINTS.iter().find_map(|path| {
        let path = PathBuf::from(path);
        let candidate = rooted_path(root, &path);

        is_socket(&candidate).then_some(CriEndpoint {
            path,
            source: CriEndpointSource::CommonPath,
        })
    })
}

pub fn discover_docker_endpoint(root: &Path, explicit: Option<&Path>) -> Option<DockerEndpoint> {
    if let Some(path) = explicit {
        let candidate = rooted_path(root, path);

        if is_socket(&candidate) {
            return Some(DockerEndpoint {
                path: path.to_path_buf(),
                source: DockerEndpointSource::Explicit,
            });
        }
    }

    COMMON_DOCKER_ENDPOINTS.iter().find_map(|path| {
        let path = PathBuf::from(path);
        let candidate = rooted_path(root, &path);

        is_socket(&candidate).then_some(DockerEndpoint {
            path,
            source: DockerEndpointSource::CommonPath,
        })
    })
}

fn parse_cri_endpoints_from_config(contents: &str) -> Vec<PathBuf> {
    contents
        .lines()
        .filter_map(|line| {
            let (key, value) = line.split_once(':')?;

            if key.trim() != "runtime-endpoint" {
                return None;
            }

            endpoint_path(value.trim().trim_matches('"').trim_matches('\''))
        })
        .collect()
}

fn endpoint_path(value: &str) -> Option<PathBuf> {
    value
        .strip_prefix("unix://")
        .or_else(|| value.strip_prefix("unix:"))
        .map(PathBuf::from)
        .or_else(|| value.starts_with('/').then(|| PathBuf::from(value)))
}

pub fn rooted_path(root: &Path, path: &Path) -> PathBuf {
    if root == Path::new("/") {
        return path.to_path_buf();
    }

    match path.strip_prefix("/") {
        Ok(stripped) => root.join(stripped),
        Err(_) => root.join(path),
    }
}

fn non_empty_string(value: &str) -> Option<String> {
    (!value.is_empty()).then(|| value.to_string())
}

#[cfg(unix)]
fn is_socket(path: &Path) -> bool {
    fs::metadata(path)
        .map(|metadata| metadata.file_type().is_socket())
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_socket(path: &Path) -> bool {
    path.exists()
}

#[cfg(all(test, unix))]
mod tests;
