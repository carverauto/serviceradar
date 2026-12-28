use super::{Config, DEFAULT_SPOOL_DIR};
use std::path::PathBuf;

/// fj#4383 add-on config contract test: decodes the committed
/// core-emitted `config_json` fixture with the REAL daemon decoder so
/// core's delivery-path emitter and this struct cannot drift apart.
/// Regenerate the fixture with
/// `cd elixir/serviceradar_core && mix serviceradar.gen.addon_contract_fixtures`.
const CORE_EMITTED_FIXTURE: &str = include_str!(
    "../../../../../go/pkg/agent/testdata/addonconfig_contract/workload-identity.json"
);

#[test]
fn decodes_core_emitted_contract_fixture() {
    let cfg: Config = serde_json::from_str(CORE_EMITTED_FIXTURE)
        .expect("core-emitted workload-identity config_json must decode with the real decoder");

    assert!(cfg.enabled);
    assert_eq!(cfg.root, Some(PathBuf::from("/")));
    assert_eq!(cfg.refresh_interval_s, 120);
    assert_eq!(cfg.max_identities, 50_000);
    assert_eq!(cfg.cluster_name.as_deref(), Some("demo-cluster"));

    let runtime = cfg.runtime.expect("runtime section present");
    assert_eq!(runtime.kind.as_deref(), Some("containerd"));
    assert_eq!(
        runtime.socket,
        Some(PathBuf::from("/run/containerd/containerd.sock"))
    );
}

#[test]
fn explicit_blank_paths_use_operational_defaults() {
    let cfg: Config = serde_json::from_str(
        r#"{
            "root": "  ",
            "spool_dir": "",
            "refresh_interval_s": 60,
            "max_identities": 50000
        }"#,
    )
    .expect("blank path config must decode");

    assert_eq!(
        cfg.root, None,
        "blank root must retain live-node / behavior"
    );
    assert_eq!(cfg.spool_dir, PathBuf::from(DEFAULT_SPOOL_DIR));
}

#[cfg(unix)]
mod docker_status_tests {
    use super::super::{Config, collect_once};
    use serde_json::{Value, json};
    use std::{fs, path::Path};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::UnixListener,
        task::JoinHandle,
    };

    fn spawn_docker_status_server(socket_path: &Path, container_id: String) -> JoinHandle<()> {
        if let Some(parent) = socket_path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        let listener = UnixListener::bind(socket_path).unwrap();
        tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let mut request = String::new();
                if stream.read_to_string(&mut request).await.is_err() {
                    continue;
                }
                let path = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or_default();
                let (status, body) = if path == "/containers/json?all=true" {
                    (200, json!([{ "Id": container_id }]).to_string())
                } else if path == format!("/containers/{container_id}/json") {
                    (
                        200,
                        json!({
                            "Id": container_id,
                            "Name": "/example",
                            "Config": {
                                "Labels": {
                                    "com.docker.compose.project": "example",
                                    "com.docker.compose.service": "worker",
                                    "example.private": "omit"
                                }
                            },
                            "State": {
                                "Status": "running",
                                "ExitCode": 0,
                                "Health": { "Status": "healthy" }
                            },
                            "RestartCount": 1
                        })
                        .to_string(),
                    )
                } else {
                    (404, json!({ "message": "not found" }).to_string())
                };
                let response = format!(
                    "HTTP/1.1 {status} Test\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            }
        })
    }

    #[tokio::test]
    async fn failed_status_poll_preserves_the_previous_snapshot() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg: Config = serde_json::from_str(
            r#"{"enabled":true,"runtime":{"type":"docker-status","socket":"/missing.sock"}}"#,
        )
        .unwrap();
        cfg.root = Some(root.path().to_path_buf());
        cfg.spool_dir = root.path().to_path_buf();
        let latest = cfg.spool_dir.join("latest.json");
        let previous = r#"{"observed_at_unix_nano":1,"identities":[]}"#;
        fs::write(&latest, previous).unwrap();
        let err = collect_once(&cfg).await.unwrap_err();
        assert_eq!(err.to_string(), "Docker status list unavailable");
        assert_eq!(fs::read_to_string(latest).unwrap(), previous);
    }

    #[tokio::test]
    async fn docker_status_discovers_run_docker_sock_when_sockets_omitted_or_blank() {
        let root = tempfile::tempdir().unwrap();
        let container_id = "a".repeat(64);
        let server =
            spawn_docker_status_server(&root.path().join("run/docker.sock"), container_id.clone());

        for raw_config in [
            r#"{"enabled":true,"runtime":{"type":"docker-status"}}"#,
            r#"{"enabled":true,"docker_endpoint":"  ","runtime":{"type":"docker-status","socket":"  "}}"#,
        ] {
            let spool = tempfile::tempdir().unwrap();
            let mut cfg: Config = serde_json::from_str(raw_config).unwrap();
            cfg.root = Some(root.path().to_path_buf());
            cfg.spool_dir = spool.path().to_path_buf();

            collect_once(&cfg).await.unwrap();

            let snapshot: Value =
                serde_json::from_str(&fs::read_to_string(spool.path().join("latest.json")).unwrap())
                    .unwrap();
            assert_eq!(snapshot["enabled"], true);
            assert!(snapshot["endpoint"].is_null());
            assert_eq!(snapshot["count"], 1);
            assert_eq!(snapshot["identities"][0]["container_id"], container_id);
            assert_eq!(
                snapshot["identities"][0]["identity"]["annotations"]["docker.state"],
                "running"
            );
            assert_eq!(
                snapshot["identities"][0]["identity"]["annotations"]["docker.health"],
                "healthy"
            );
            assert!(!snapshot.to_string().contains("omit"));
        }

        server.abort();
    }

    #[tokio::test]
    async fn docker_status_explicit_socket_precedence_never_falls_back() {
        let root = tempfile::tempdir().unwrap();
        let var_run_server =
            spawn_docker_status_server(&root.path().join("var/run/docker.sock"), "1".repeat(64));
        let run_server =
            spawn_docker_status_server(&root.path().join("run/docker.sock"), "2".repeat(64));
        let custom_id = "3".repeat(64);
        let custom_server =
            spawn_docker_status_server(&root.path().join("custom.sock"), custom_id.clone());

        let previous = r#"{"observed_at_unix_nano":1,"identities":[]}"#;

        for raw_config in [
            r#"{"enabled":true,"docker_endpoint":"/custom.sock","runtime":{"type":"docker-status","socket":"/missing.sock"}}"#,
            r#"{"enabled":true,"docker_endpoint":"/missing.sock","runtime":{"type":"docker-status","socket":"  "}}"#,
        ] {
            let spool = tempfile::tempdir().unwrap();
            let latest = spool.path().join("latest.json");
            fs::write(&latest, previous).unwrap();

            let mut cfg: Config = serde_json::from_str(raw_config).unwrap();
            cfg.root = Some(root.path().to_path_buf());
            cfg.spool_dir = spool.path().to_path_buf();

            let err = collect_once(&cfg).await.unwrap_err();
            assert_eq!(err.to_string(), "Docker status list unavailable");
            assert_eq!(fs::read_to_string(&latest).unwrap(), previous);
        }

        let spool = tempfile::tempdir().unwrap();
        let mut cfg: Config = serde_json::from_str(
            r#"{"enabled":true,"docker_endpoint":"/custom.sock","runtime":{"type":"docker-status","socket":"  "}}"#,
        )
        .unwrap();
        cfg.root = Some(root.path().to_path_buf());
        cfg.spool_dir = spool.path().to_path_buf();

        collect_once(&cfg).await.unwrap();
        let snapshot: Value =
            serde_json::from_str(&fs::read_to_string(spool.path().join("latest.json")).unwrap())
                .unwrap();
        assert_eq!(snapshot["identities"][0]["container_id"], custom_id);

        var_run_server.abort();
        run_server.abort();
        custom_server.abort();
    }

    #[tokio::test]
    async fn docker_status_without_configured_or_common_socket_preserves_previous_snapshot() {
        let root = tempfile::tempdir().unwrap();
        let spool = tempfile::tempdir().unwrap();
        let latest = spool.path().join("latest.json");
        let previous = r#"{"observed_at_unix_nano":1,"identities":[]}"#;
        fs::write(&latest, previous).unwrap();

        let mut cfg: Config =
            serde_json::from_str(r#"{"enabled":true,"runtime":{"type":"docker-status"}}"#).unwrap();
        cfg.root = Some(root.path().to_path_buf());
        cfg.spool_dir = spool.path().to_path_buf();

        let err = collect_once(&cfg).await.unwrap_err();
        assert_eq!(err.to_string(), "no_docker_endpoint_discovered");
        assert_eq!(fs::read_to_string(&latest).unwrap(), previous);
    }
}
