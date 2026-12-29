use crate::{
    CriContainerLookup, DockerEndpoint, MetadataConfidence, RuntimeSource, WorkloadIdentity,
    WorkloadIdentityBackend, non_empty_string,
};
use anyhow::{Context, Result};
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
};
pub mod stats;
pub mod status;
pub struct DockerRuntimeClient {
    endpoint: DockerEndpoint,
}

impl DockerRuntimeClient {
    pub async fn connect(endpoint: &DockerEndpoint) -> Result<Self> {
        UnixStream::connect(&endpoint.path)
            .await
            .with_context(|| format!("connect to Docker socket {}", endpoint.path.display()))?;

        Ok(Self {
            endpoint: endpoint.clone(),
        })
    }

    pub async fn list_container_identities(&mut self) -> Result<Vec<CriContainerLookup>> {
        let containers: Vec<DockerContainerSummary> =
            docker_get_json(&self.endpoint.path, "/containers/json?all=false")
                .await
                .context("list Docker containers")?;

        let mut identities = Vec::with_capacity(containers.len());

        for container in containers {
            if let Some(identity) = self.identity_for_container(container).await? {
                let container_id = identity.container_id.clone().unwrap_or_default();
                identities.push(CriContainerLookup {
                    container_id,
                    identity,
                });
            }
        }

        Ok(identities)
    }

    pub async fn container_identity(
        &mut self,
        container_id: &str,
    ) -> Result<Option<WorkloadIdentity>> {
        let safe_id = docker_safe_container_id(container_id)?;
        let inspect: DockerContainerInspect =
            docker_get_json(&self.endpoint.path, &format!("/containers/{safe_id}/json"))
                .await
                .with_context(|| format!("inspect Docker container {container_id}"))?;

        Ok(Some(identity_from_docker(None, &inspect)))
    }

    async fn identity_for_container(
        &mut self,
        container: DockerContainerSummary,
    ) -> Result<Option<WorkloadIdentity>> {
        if container.id.is_empty() {
            return Ok(None);
        }

        let safe_id = docker_safe_container_id(&container.id)?;
        let inspect: DockerContainerInspect =
            docker_get_json(&self.endpoint.path, &format!("/containers/{safe_id}/json"))
                .await
                .with_context(|| format!("inspect Docker container {}", container.id))?;

        Ok(Some(identity_from_docker(Some(&container), &inspect)))
    }
}

impl WorkloadIdentityBackend for DockerRuntimeClient {
    fn backend_name(&self) -> &'static str {
        RuntimeSource::Docker.as_str()
    }

    async fn list_container_identities(&mut self) -> Result<Vec<CriContainerLookup>> {
        DockerRuntimeClient::list_container_identities(self).await
    }

    async fn container_identity(&mut self, container_id: &str) -> Result<Option<WorkloadIdentity>> {
        DockerRuntimeClient::container_identity(self, container_id).await
    }
}

#[derive(Debug, Deserialize)]
struct DockerContainerSummary {
    #[serde(rename = "Id", default)]
    id: String,
    #[serde(rename = "Names", default)]
    names: Vec<String>,
    #[serde(rename = "Image", default)]
    image: String,
    #[serde(rename = "ImageID", default)]
    image_id: String,
    #[serde(rename = "Labels", default)]
    labels: std::collections::HashMap<String, String>,
}

#[derive(Debug, Deserialize)]
struct DockerContainerInspect {
    #[serde(rename = "Id", default)]
    id: String,
    #[serde(rename = "Name", default)]
    name: String,
    #[serde(rename = "Image", default)]
    image_ref: String,
    #[serde(rename = "Config", default)]
    config: Option<DockerContainerConfig>,
    #[serde(rename = "State", default)]
    state: Option<DockerContainerState>,
    #[serde(rename = "HostConfig", default)]
    host_config: Option<DockerHostConfig>,
}

#[derive(Debug, Default, Deserialize)]
struct DockerContainerConfig {
    #[serde(rename = "Image", default)]
    image: String,
    #[serde(rename = "Labels", default)]
    labels: std::collections::HashMap<String, String>,
}

#[derive(Debug, Default, Deserialize)]
struct DockerContainerState {
    #[serde(rename = "Pid", default)]
    pid: u32,
}

#[derive(Debug, Default, Deserialize)]
struct DockerHostConfig {
    #[serde(rename = "CgroupParent", default)]
    cgroup_parent: String,
}

fn identity_from_docker(
    summary: Option<&DockerContainerSummary>,
    inspect: &DockerContainerInspect,
) -> WorkloadIdentity {
    let labels = docker_labels(summary, inspect);
    let container_name = docker_container_name(summary, inspect);

    WorkloadIdentity {
        pod_sandbox_id: None,
        pod_name: None,
        pod_namespace: None,
        pod_uid: None,
        container_id: non_empty_string(&inspect.id)
            .or_else(|| summary.and_then(|summary| non_empty_string(&summary.id))),
        container_name,
        image: inspect
            .config
            .as_ref()
            .and_then(|config| non_empty_string(&config.image))
            .or_else(|| summary.and_then(|summary| non_empty_string(&summary.image))),
        image_ref: non_empty_string(&inspect.image_ref)
            .or_else(|| summary.and_then(|summary| non_empty_string(&summary.image_id))),
        runtime_pid: inspect
            .state
            .as_ref()
            .and_then(|state| (state.pid > 0).then_some(state.pid)),
        cgroup_path: inspect
            .host_config
            .as_ref()
            .and_then(|host_config| non_empty_string(&host_config.cgroup_parent)),
        labels,
        annotations: BTreeMap::new(),
        runtime_source: RuntimeSource::Docker,
        confidence: MetadataConfidence::High,
        degradation_reason: None,
    }
}

fn docker_container_name(
    summary: Option<&DockerContainerSummary>,
    inspect: &DockerContainerInspect,
) -> Option<String> {
    non_empty_string(inspect.name.trim_start_matches('/')).or_else(|| {
        summary.and_then(|summary| {
            summary
                .names
                .iter()
                .find_map(|name| non_empty_string(name.trim_start_matches('/')))
        })
    })
}

fn docker_labels(
    summary: Option<&DockerContainerSummary>,
    inspect: &DockerContainerInspect,
) -> BTreeMap<String, String> {
    let mut labels = BTreeMap::new();
    if let Some(summary) = summary {
        labels.extend(
            summary
                .labels
                .iter()
                .map(|(key, value)| (key.clone(), value.clone())),
        );
    }
    if let Some(config) = inspect.config.as_ref() {
        labels.extend(
            config
                .labels
                .iter()
                .map(|(key, value)| (key.clone(), value.clone())),
        );
    }

    labels
}

async fn docker_get_json<T>(socket_path: &Path, path: &str) -> Result<T>
where
    T: for<'de> Deserialize<'de>,
{
    docker_read(socket_path, path, u64::MAX).await
}

async fn docker_read<T: for<'de> Deserialize<'de>>(
    socket_path: &Path,
    path: &str,
    limit: u64,
) -> Result<T> {
    let mut stream = UnixStream::connect(socket_path)
        .await
        .with_context(|| format!("connect to Docker socket {}", socket_path.display()))?;
    let request = format!(
        "GET {path} HTTP/1.1\r\nHost: docker\r\nConnection: close\r\nAccept: application/json\r\n\r\n"
    );
    stream
        .write_all(request.as_bytes())
        .await
        .context("write Docker API request")?;

    // GET ends at the blank line. A write half-close here can cause Docker
    // to cancel a pending stats read and return an empty 200 response.
    // Connection: close lets the daemon signal the end of its response.
    let mut response = Vec::new();
    stream
        .take(limit.saturating_add(1))
        .read_to_end(&mut response)
        .await
        .context("read Docker API response")?;

    anyhow::ensure!(
        response.len() as u64 <= limit,
        "oversized Docker API response"
    );
    let body = docker_response_body(&response)?;
    serde_json::from_slice(&body).context("decode Docker API JSON")
}

fn docker_response_body(response: &[u8]) -> Result<Vec<u8>> {
    let header_end = response
        .windows(4)
        .position(|window| window == b"\r\n\r\n")
        .context("Docker API response missing header terminator")?;
    let headers = std::str::from_utf8(&response[..header_end])
        .context("Docker API response headers are not UTF-8")?;
    let mut lines = headers.lines();
    let status = lines.next().unwrap_or_default();
    let status_code = status
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .unwrap_or_default();
    if !(200..300).contains(&status_code) {
        anyhow::bail!("Docker API request failed: {status}");
    }

    if headers
        .lines()
        .any(|line| line.eq_ignore_ascii_case("transfer-encoding: chunked"))
    {
        return decode_http_chunks(&response[header_end + 4..]);
    }

    Ok(response[header_end + 4..].to_vec())
}

fn decode_http_chunks(body: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut offset = 0usize;

    loop {
        let size_end = body[offset..]
            .windows(2)
            .position(|window| window == b"\r\n")
            .map(|idx| offset + idx)
            .context("chunked Docker API response missing chunk size")?;
        let size_line =
            std::str::from_utf8(&body[offset..size_end]).context("chunk size is not UTF-8")?;
        let size_hex = size_line.split(';').next().unwrap_or_default().trim();
        let size = usize::from_str_radix(size_hex, 16).context("invalid chunk size")?;
        offset = size_end + 2;

        if size == 0 {
            return Ok(out);
        }
        if body.len() < offset + size + 2 {
            anyhow::bail!("chunked Docker API response ended early");
        }

        out.extend_from_slice(&body[offset..offset + size]);
        offset += size;
        if body.get(offset..offset + 2) != Some(b"\r\n") {
            anyhow::bail!("chunked Docker API response missing chunk terminator");
        }
        offset += 2;
    }
}

fn docker_safe_container_id(container_id: &str) -> Result<&str> {
    let trimmed = container_id.trim();
    if trimmed.is_empty()
        || !trimmed
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit() || byte == b'-' || byte == b'_')
    {
        anyhow::bail!("Docker container id is invalid: {container_id:?}");
    }

    Ok(trimmed)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn maps_docker_container_to_workload_identity() {
        let summary = DockerContainerSummary {
            id: "0123456789abcdef".to_string(),
            names: vec!["/compose-web-1".to_string()],
            image: "nginx:alpine".to_string(),
            image_id: "sha256:summary".to_string(),
            labels: [(
                "com.docker.compose.project".to_string(),
                "demo-stack".to_string(),
            )]
            .into(),
        };
        let inspect = DockerContainerInspect {
            id: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".to_string(),
            name: "/compose-web-1".to_string(),
            image_ref: "sha256:inspect".to_string(),
            config: Some(DockerContainerConfig {
                image: "nginx:1.27-alpine".to_string(),
                labels: [
                    (
                        "com.docker.compose.project".to_string(),
                        "demo-stack".to_string(),
                    ),
                    ("com.docker.compose.service".to_string(), "web".to_string()),
                ]
                .into(),
            }),
            state: Some(DockerContainerState { pid: 4242 }),
            host_config: Some(DockerHostConfig {
                cgroup_parent: "/system.slice/docker.scope".to_string(),
            }),
        };

        let identity = identity_from_docker(Some(&summary), &inspect);

        assert_eq!(
            identity.container_id.as_deref(),
            Some("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        );
        assert_eq!(identity.container_name.as_deref(), Some("compose-web-1"));
        assert_eq!(identity.image.as_deref(), Some("nginx:1.27-alpine"));
        assert_eq!(identity.image_ref.as_deref(), Some("sha256:inspect"));
        assert_eq!(identity.runtime_pid, Some(4242));
        assert_eq!(
            identity
                .labels
                .get("com.docker.compose.service")
                .map(String::as_str),
            Some("web")
        );
        assert_eq!(identity.runtime_source, RuntimeSource::Docker);
        assert_eq!(identity.confidence, MetadataConfidence::High);
    }
}
