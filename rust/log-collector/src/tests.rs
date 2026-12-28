use super::*;

#[test]
fn completed_pipeline_is_an_error() {
    let err = unexpected_pipeline_exit(Some(Ok(Ok("flowgger")))).unwrap_err();

    assert_eq!(err.to_string(), "flowgger pipeline exited unexpectedly");
}

#[tokio::test]
async fn panicked_pipeline_is_an_error() {
    let join_error = tokio::spawn(async { panic!("pipeline panic") })
        .await
        .unwrap_err();

    let err = unexpected_pipeline_exit(Some(Err(join_error))).unwrap_err();

    assert!(err.to_string().contains("pipeline task failed"));
    assert!(err.to_string().contains("panicked"));
}

#[cfg(feature = "syslog")]
const FLOWGGER_BASE: &str = r#"
[input]
type = "udp"
listen = "0.0.0.0:514"
[[inputs]]
type = "tcp"
listen = "0.0.0.0:514"
[[inputs]]
type = "tcp"
listen = "0.0.0.0:5514"
[[inputs]]
type = "tls"
listen = "0.0.0.0:514"
[output]
nats_url = "nats://old:4222"
nats_timeout_ms = 5000
"#;

#[cfg(feature = "syslog")]
async fn flowgger_table(base_toml: &str, pinned: Option<&str>) -> toml::Table {
    flowgger_table_with_subject(base_toml, "logs.normalized.syslog", pinned).await
}

#[cfg(feature = "syslog")]
async fn flowgger_table_with_subject(
    base_toml: &str,
    env_subject: &str,
    pinned: Option<&str>,
) -> toml::Table {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().join("flowgger.toml");
    std::fs::write(&base, base_toml).unwrap();
    let pinned_path = pinned.map(|raw| {
        let path = dir.path().join("pinned.toml");
        std::fs::write(&path, raw).unwrap();
        path.to_string_lossy().into_owned()
    });
    let overrides = FlowggerEnvOverrides {
        listen: Some("127.0.0.1:1514".to_string()),
        nats_url: Some("tls://nats.example.com:4222".to_string()),
        nats_creds_file: Some("/creds/fg.creds".to_string()),
        nats_subject: Some(env_subject.to_string()),
        nats_stream: Some("custom-events".to_string()),
    };
    let loaded = load_flowgger_config(base.to_str().unwrap(), &overrides, pinned_path)
        .await
        .unwrap();
    toml::from_str(&loaded).unwrap()
}

#[cfg(feature = "syslog")]
#[tokio::test]
async fn flowgger_env_overrides_move_only_matching_tcp_listeners() {
    let expected: toml::Table = toml::from_str(
        r#"
[input]
type = "udp"
listen = "127.0.0.1:1514"
[[inputs]]
type = "tcp"
listen = "127.0.0.1:1514"
[[inputs]]
type = "tcp"
listen = "0.0.0.0:5514"
[[inputs]]
type = "tls"
listen = "0.0.0.0:514"
[output]
nats_url = "tls://nats.example.com:4222"
nats_timeout_ms = 5000
nats_creds_file = "/creds/fg.creds"
nats_subject = "logs.normalized.syslog"
nats_stream = "custom-events"
"#,
    )
    .unwrap();

    assert_eq!(flowgger_table(FLOWGGER_BASE, None).await, expected);
}

#[cfg(feature = "syslog")]
#[tokio::test]
async fn flowgger_listen_override_matches_default_addresses() {
    let moved = Some("127.0.0.1:1514");
    for (primary, tcp) in [
        ("", ""),
        ("", "listen = \"0.0.0.0:514\""),
        ("listen = \"0.0.0.0:514\"", ""),
    ] {
        let base = format!(
            "[input]\ntype = \"udp\"\n{primary}\n[[inputs]]\ntype = \"tcp\"\n{tcp}\n[[inputs]]\ntype = \"tls\"\n"
        );
        let table = flowgger_table(&base, None).await;

        assert_eq!(table["input"]["listen"].as_str(), moved, "{base}");
        assert_eq!(table["inputs"][0]["listen"].as_str(), moved, "{base}");
        assert!(table["inputs"][1].get("listen").is_none(), "{base}");
    }

    let table = flowgger_table(
        "[input]\ntype = \"udp\"\nlisten = \"0.0.0.0:5514\"\n[[inputs]]\ntype = \"tcp\"\n",
        None,
    )
    .await;
    assert_eq!(table["input"]["listen"].as_str(), moved);
    assert!(table["inputs"][0].get("listen").is_none());
}

#[cfg(feature = "syslog")]
#[tokio::test]
async fn flowgger_listen_override_leaves_non_udp_primary_alone() {
    for input_type in ["type = \"tls\"", "type = \"tcp\"", ""] {
        let base = format!(
            "[input]\n{input_type}\nlisten = \"0.0.0.0:514\"\n[[inputs]]\ntype = \"tcp\"\nlisten = \"0.0.0.0:514\"\n"
        );
        let before: toml::Table = toml::from_str(&base).unwrap();
        let table = flowgger_table(&base, None).await;

        assert_eq!(table["input"], before["input"], "{base}");
        assert_eq!(table["inputs"], before["inputs"], "{base}");
    }
}

#[cfg(feature = "syslog")]
#[tokio::test]
async fn pinned_flowgger_settings_win_over_env_overrides() {
    let table = flowgger_table_with_subject(
        FLOWGGER_BASE,
        "logs.env.override",
        Some(
            r#"
[input]
listen = "192.0.2.10:514"
[[inputs]]
type = "tcp"
listen = "192.0.2.10:601"
[output]
nats_subject = "logs.normalized.syslog"
"#,
        ),
    )
    .await;
    let expected: toml::Table = toml::from_str(
        r#"
[input]
type = "udp"
listen = "192.0.2.10:514"
[[inputs]]
type = "tcp"
listen = "192.0.2.10:601"
[output]
nats_url = "tls://nats.example.com:4222"
nats_timeout_ms = 5000
nats_creds_file = "/creds/fg.creds"
nats_subject = "logs.normalized.syslog"
nats_stream = "custom-events"
"#,
    )
    .unwrap();

    assert_eq!(table, expected);
}

#[tokio::test]
async fn collector_env_overrides_apply_before_pinned_overlay() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().join("log-collector.toml");
    let pinned = dir.path().join("pinned.toml");
    std::fs::write(
            &base,
            "[health]\nlisten_addr = \"0.0.0.0:50044\"\n[flowgger]\nenabled = true\nconfig_file = \"/etc/serviceradar/flowgger.toml\"\n[otel]\nenabled = true\nconfig_file = \"/etc/serviceradar/otel.toml\"\n",
        )
        .unwrap();
    std::fs::write(
        &pinned,
        "[flowgger]\nconfig_file = \"/pinned/flowgger.toml\"\n",
    )
    .unwrap();

    let vars: std::collections::HashMap<&str, &str> = [
        ("LOG_COLLECTOR_HEALTH_LISTEN_ADDR", "127.0.0.1:50144"),
        ("FLOWGGER_CONFIG_PATH", "/env/flowgger.toml"),
        ("OTEL_CONFIG_PATH", "/env/otel.toml"),
    ]
    .into_iter()
    .collect();
    let overrides = CollectorEnvOverrides::from_env(|k| vars.get(k).map(|v| (*v).to_string()));
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "log-collector".to_string(),
        config_path: base.to_string_lossy().into_owned(),
        format: ConfigFormat::Toml,
        pinned_path: Some(pinned.to_string_lossy().into_owned()),
    })
    .await
    .unwrap();
    let cfg: config::Config = bootstrap
        .load_with(|cfg: &mut config::Config| overrides.apply(cfg))
        .await
        .unwrap();

    assert_eq!(cfg.health.listen_addr, "127.0.0.1:50144");
    assert_eq!(cfg.flowgger.config_file, "/pinned/flowgger.toml");
    assert_eq!(cfg.otel.config_file, "/env/otel.toml");
}

#[cfg(feature = "otel")]
#[test]
fn inactive_otel_skips_invalid_otel_port_validation() {
    let lookup = |k: &str| {
        if k == "OTEL_PORT" {
            Some("not-a-port".to_string())
        } else {
            None
        }
    };
    assert!(
        resolve_active_otel_overrides(false, lookup)
            .unwrap()
            .is_none()
    );
    assert!(resolve_active_otel_overrides(true, lookup).is_err());
}

#[cfg(feature = "otel")]
fn otel_env(vars: &[(&str, &str)]) -> Result<OtelEnvOverrides> {
    let vars: std::collections::HashMap<String, String> = vars
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    OtelEnvOverrides::from_env(|key| vars.get(key).cloned())
}

#[cfg(feature = "otel")]
#[test]
fn otel_env_overrides_apply_to_typed_config() {
    let overrides = otel_env(&[
        ("OTEL_BIND_ADDRESS", "127.0.0.1"),
        ("OTEL_PORT", "14317"),
        ("OTEL_NATS_URL", "tls://nats.example.com:4222"),
        ("OTEL_NATS_CREDS_FILE", "/creds/otel.creds"),
        ("OTEL_SUBJECT", "otel.custom"),
        ("OTEL_LOGS_SUBJECT", "logs.otel.custom"),
        ("OTEL_STREAM", "otel-events"),
    ])
    .unwrap();
    let mut cfg: otel::config::Config = toml::from_str(
        "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[nats]\nurl = \"nats://old:4222\"\n",
    )
    .unwrap();
    overrides.apply(&mut cfg);

    assert_eq!(cfg.server.bind_address, "127.0.0.1");
    assert_eq!(cfg.server.port, 14317);
    let nats = cfg.nats.unwrap();
    assert_eq!(nats.url, "tls://nats.example.com:4222");
    assert_eq!(nats.creds_file.as_deref(), Some("/creds/otel.creds"));
    assert_eq!(nats.subject, "otel.custom");
    assert_eq!(nats.logs_subject.as_deref(), Some("logs.otel.custom"));
    assert_eq!(nats.stream, "otel-events");
}

#[cfg(feature = "otel")]
#[test]
fn otel_bind_address_moves_wildcard_http_and_metrics_listeners() {
    let overrides = otel_env(&[("OTEL_BIND_ADDRESS", "127.0.0.1")]).unwrap();
    for (configured, expected) in [("0.0.0.0", "127.0.0.1"), ("192.0.2.10", "192.0.2.10")] {
        let mut cfg: otel::config::Config = toml::from_str(&format!(
                "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[server.http]\nbind_address = \"{configured}\"\nport = 4318\n[server.metrics]\nbind_address = \"{configured}\"\nport = 9090\n"
            ))
            .unwrap();
        overrides.apply(&mut cfg);

        assert_eq!(cfg.bind_address(), "127.0.0.1:4317");
        assert_eq!(cfg.http_address(), format!("{expected}:4318"));
        assert_eq!(cfg.metrics_address(), Some(format!("{expected}:9090")));
    }
}

#[cfg(feature = "otel")]
#[test]
fn otel_port_outside_u16_is_rejected() {
    assert!(otel_env(&[("OTEL_PORT", "65536")]).is_err());
    assert!(otel_env(&[("OTEL_PORT", "-1")]).is_err());
    assert_eq!(
        otel_env(&[("OTEL_PORT", "65535")]).unwrap().port,
        Some(65535)
    );
}

#[cfg(feature = "otel")]
#[tokio::test]
async fn pinned_overlay_wins_over_env_overrides() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().join("otel.toml");
    let pinned = dir.path().join("pinned.toml");
    std::fs::write(
        &base,
        "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[nats]\nurl = \"nats://old:4222\"\n",
    )
    .unwrap();
    std::fs::write(
        &pinned,
        "[server]\nbind_address = \"192.0.2.10\"\nport = 24317\n",
    )
    .unwrap();

    let overrides = otel_env(&[
        ("OTEL_PORT", "14317"),
        ("OTEL_BIND_ADDRESS", "127.0.0.1"),
        ("OTEL_NATS_URL", "tls://nats.example.com:4222"),
    ])
    .unwrap();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "otel".to_string(),
        config_path: base.to_string_lossy().into_owned(),
        format: ConfigFormat::Toml,
        pinned_path: Some(pinned.to_string_lossy().into_owned()),
    })
    .await
    .unwrap();
    let cfg: otel::config::Config = bootstrap
        .load_with(|cfg: &mut otel::config::Config| overrides.apply(cfg))
        .await
        .unwrap();

    assert_eq!(cfg.server.port, 24317);
    assert_eq!(cfg.server.bind_address, "192.0.2.10");
    assert_eq!(cfg.nats.unwrap().url, "tls://nats.example.com:4222");
}
