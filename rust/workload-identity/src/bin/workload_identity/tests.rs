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
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::UnixListener,
        task::JoinHandle,
    };

    fn spawn_docker_status_server(socket_path: &Path, container_id: String) -> JoinHandle<()> {
        serve(socket_path, move |path| {
            if path == "/containers/json?all=true" {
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
            }
        })
    }

    fn serve(
        socket_path: &Path,
        mut respond: impl FnMut(&str) -> (u16, String) + Send + 'static,
    ) -> JoinHandle<()> {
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
                let mut reader = BufReader::new(&mut stream);
                while !request.ends_with("\r\n\r\n") {
                    assert_ne!(reader.read_line(&mut request).await.unwrap(), 0);
                }
                let path = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or_default();
                let (status, body) = respond(path);
                let response = format!(
                    "HTTP/1.1 {status} Test\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            }
        })
    }

    fn read_snapshot(spool: &Path) -> Value {
        let raw = fs::read_to_string(spool.join("latest.json")).unwrap();
        serde_json::from_str(&raw).unwrap()
    }

    fn rfc3339_offset(seconds: i64) -> String {
        (chrono::Utc::now() + chrono::Duration::seconds(seconds))
            .to_rfc3339_opts(chrono::SecondsFormat::Nanos, true)
    }

    #[tokio::test]
    async fn resource_poll_is_opt_in_separate_and_restarts_change_the_anchor() {
        let root = tempfile::tempdir().unwrap();
        let spool = tempfile::tempdir().unwrap();
        let mut cfg: Config = serde_json::from_str(
            r#"{"runtime":{"type":"docker-status"},"collect_docker_metrics":true}"#,
        )
        .unwrap();
        cfg.root = Some(root.path().to_owned());
        cfg.spool_dir = spool.path().to_owned();
        let running = "a".repeat(64);
        let denied = "b".repeat(64);
        let stopped = "c".repeat(64);
        let no_start = "d".repeat(64);
        let paths = [running.clone(), denied.clone(), stopped, no_start];
        let (send, mut stats_requests) = tokio::sync::mpsc::unbounded_channel();
        let base_secs = (chrono::Utc::now() - chrono::Duration::seconds(60)).timestamp() as u64;
        let mut cycle = 0u64;
        let server = serve(&root.path().join("run/docker.sock"), move |path| {
            if path == "/containers/json?all=true" {
                cycle += 1;
                return (
                    200,
                    json!(paths.each_ref().map(|id| json!({"Id":id}))).to_string(),
                );
            }
            for (i, id) in paths.iter().enumerate() {
                if path == format!("/containers/{id}/json") {
                    let started = format!("1970-01-01T00:00:0{cycle}.000000009Z");
                    return (
                        200,
                        json!({
                            "Id":id,"Name":"/example",
                            "State":{"Status":if i==2 {"exited"} else {"running"},
                                     "StartedAt": if i==3 {"unknown"} else {&started}},
                            "Config":{"Labels":{"com.docker.compose.project":"stack",
                                                "com.docker.compose.service":"worker",
                                                "private":"omit"}}
                        })
                        .to_string(),
                    );
                }
            }
            send.send(path.to_owned()).unwrap();
            if path == format!("/containers/{}/stats?stream=false&one-shot=true", paths[0]) {
                let read = chrono::DateTime::from_timestamp((base_secs + cycle) as i64, 17)
                    .unwrap()
                    .to_rfc3339_opts(chrono::SecondsFormat::Nanos, true);
                return (200, json!({
                    "read":read,
                    "cpu_stats":{"cpu_usage":{"total_usage":8123, "usage_in_usermode":6999,"usage_in_kernelmode":1124}},
                    "blkio_stats":{"io_service_bytes_recursive":[{"op":"Read","value":42}],"io_serviced_recursive":[{"op":"Write","value":5}]},
                    "memory_stats":{"usage":4032},"pids_stats":{"current":3},
                    "networks":{"omit":{}}
                }).to_string());
            }
            (403, json!({"message":"omit"}).to_string())
        });
        let file = spool.path().join("resource-metrics.json");
        let mut previous = Value::Null;
        for cycle in [1u64, 2] {
            collect_once(&cfg).await.unwrap();
            let inventory = read_snapshot(spool.path());
            assert_eq!(inventory["count"], 4);
            if cycle == 2 {
                assert_eq!(inventory["identities"], previous);
            }
            previous = inventory["identities"].clone();
            let mut requests: Vec<_> =
                std::iter::from_fn(|| stats_requests.try_recv().ok()).collect();
            requests.sort();
            assert_eq!(
                requests,
                [&running, &denied]
                    .map(|id| format!("/containers/{id}/stats?stream=false&one-shot=true"))
            );
            let metrics: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
            let snapshot_at = metrics["observed_at_unix_nano"].as_u64().unwrap();
            let workload_at = (base_secs + cycle) * 1_000_000_000 + 17;
            assert!(snapshot_at >= workload_at);
            assert!(snapshot_at - workload_at <= 5 * 60 * 1_000_000_000);
            assert_eq!(
                metrics["workloads"],
                json!([{
                    "container_id": running, "container_name":"example",
                    "compose_project":"stack", "compose_service":"worker",
                    "reset_anchor": format!("{running}:{cycle}000000009"),
                    "observed_at_unix_nano": workload_at,
                    "counters": {"cpu.usage_usec":8, "cpu.user_usec":6,"cpu.system_usec":1,"io.rbytes":42,"io.wios":5},
                    "gauges":{"memory.current":4032,"pids.current":3}
                }])
            );
        }
        cfg.collect_docker_metrics = false;
        collect_once(&cfg).await.unwrap();
        assert!(!file.exists());
        assert!(stats_requests.try_recv().is_err());
        server.abort();
    }

    #[tokio::test]
    async fn restart_during_sampling_preserves_inventory_and_discards_the_unverified_reading() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg: Config = serde_json::from_str(
            r#"{"runtime":{"type":"docker-status"},"collect_docker_metrics":true}"#,
        )
        .unwrap();
        cfg.root = Some(root.path().to_owned());
        cfg.spool_dir = root.path().to_owned();
        let mut start = "1970-01-01T00:00:01.000000001Z";
        let id = "f".repeat(64);
        let server = serve(&root.path().join("run/docker.sock"), move |path| {
            if path == "/containers/json?all=true" {
                return (200, json!([{"Id":id}]).to_string());
            }
            if path == format!("/containers/{id}/json") {
                return (
                    200,
                    json!({
                        "Id":id, "Name":"/worker",
                        "State":{"Status":"running","StartedAt":start}
                    })
                    .to_string(),
                );
            }
            assert_eq!(
                path,
                format!("/containers/{id}/stats?stream=false&one-shot=true")
            );
            start = "1970-01-01T00:00:01.000000002Z";
            (
                200,
                json!({
                    "id":id, "read":rfc3339_offset(-5),
                    "cpu_stats":{"cpu_usage":{"total_usage":7000}}
                })
                .to_string(),
            )
        });

        let metrics = || {
            let bytes = fs::read(root.path().join("resource-metrics.json")).unwrap();
            serde_json::from_slice::<Value>(&bytes).unwrap()
        };
        collect_once(&cfg).await.unwrap();
        let inventory = read_snapshot(root.path());
        assert_eq!(inventory["count"], 1);
        assert_eq!(metrics()["workloads"], json!([]));
        collect_once(&cfg).await.unwrap();
        assert_eq!(
            read_snapshot(root.path())["identities"],
            inventory["identities"]
        );
        let stable = metrics();
        assert_eq!(
            stable["workloads"][0]["reset_anchor"],
            format!("{}:1000000002", "f".repeat(64))
        );
        assert_eq!(stable["workloads"][0]["counters"]["cpu.usage_usec"], 7);
        server.abort();
    }

    #[tokio::test]
    async fn more_than_128_metrics_targets_keeps_complete_inventory() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg: Config = serde_json::from_str(
            r#"{"runtime":{"type":"docker-status"},"collect_docker_metrics":true}"#,
        )
        .unwrap();
        cfg.root = Some(root.path().to_owned());
        cfg.spool_dir = root.path().to_owned();
        let server = serve(&root.path().join("run/docker.sock"), move |path| {
            if path == "/containers/json?all=true" {
                let ids: Vec<_> = (1..=130)
                    .map(|i| json!({"Id":format!("{i:064x}")}))
                    .collect();
                return (200, json!(ids).to_string());
            }
            let id = path.split('/').nth(2).unwrap();
            if path.ends_with("/json") {
                return (
                    200,
                    json!({"Id":id,"Name":"/worker",
                        "State":{"Status":"running","StartedAt":"1970-01-01T00:00:01Z"}
                    })
                    .to_string(),
                );
            }
            (
                200,
                json!({"id":id,"read":rfc3339_offset(-5),"pids_stats":{"current":1}})
                    .to_string(),
            )
        });
        collect_once(&cfg).await.unwrap();
        assert_eq!(read_snapshot(root.path())["count"], 130);
        let bytes = fs::read(root.path().join("resource-metrics.json")).unwrap();
        let metrics: Value = serde_json::from_slice(&bytes).unwrap();
        let workloads = metrics["workloads"].as_array().unwrap();
        assert_eq!(workloads.len(), 128);
        assert!(workloads.iter().all(|w| w.get("compose_service").is_none()));
        server.abort();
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

            let snapshot = read_snapshot(spool.path());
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
        let snapshot = read_snapshot(spool.path());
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
