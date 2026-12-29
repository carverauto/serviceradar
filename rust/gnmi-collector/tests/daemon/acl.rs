// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[tokio::test]
async fn least_privilege_nats_acl_enforces_pool_isolation_and_custom_inbox_prefix() -> Result<()> {
    install_aws_lc();
    tokio::task::LocalSet::new()
        .run_until(timeout(Duration::from_secs(20), async {
        let dir = tempfile::tempdir()?;

        let mut ca_params = CertificateParams::default();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let issue_cert = |cn: &str, sans: &[&str]| -> Result<(String, String)> {
            let mut params = CertificateParams::new(
                sans.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>(),
            )?;
            params
                .distinguished_name
                .push(rcgen::DnType::CommonName, cn);
            let key = KeyPair::generate()?;
            let cert = params.signed_by(&key, &issuer)?;
            Ok((cert.pem(), key.serialize_pem()))
        };

        let (srv_pem, srv_key) = issue_cert("serviceradar-nats", &["localhost", "127.0.0.1"])?;
        let (core_pem, core_key) = issue_cert("serviceradar-core", &["localhost"])?;
        let (gnmi_pem, gnmi_key) = issue_cert("serviceradar-gnmi-collector", &["localhost"])?;

        let ca_path = dir.path().join("root.pem");
        let srv_cert_path = dir.path().join("nats.pem");
        let srv_key_path = dir.path().join("nats-key.pem");
        let core_cert_path = dir.path().join("core.pem");
        let core_key_path = dir.path().join("core-key.pem");
        let gnmi_cert_path = dir.path().join("gnmi.pem");
        let gnmi_key_path = dir.path().join("gnmi-key.pem");
        std::fs::write(&ca_path, ca_cert.pem())?;
        std::fs::write(&srv_cert_path, srv_pem)?;
        std::fs::write(&srv_key_path, srv_key)?;
        std::fs::write(&core_cert_path, core_pem)?;
        std::fs::write(&core_key_path, core_key)?;
        std::fs::write(&gnmi_cert_path, gnmi_pem)?;
        std::fs::write(&gnmi_key_path, gnmi_key)?;

        let addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let conf_path = dir.path().join("nats.conf");
        let store_dir = dir.path().join("store");
        let conf = format!(
            r#"
listen: 127.0.0.1:{port}
jetstream {{
  store_dir: "{store}"
}}
tls {{
  cert_file: "{srv_cert}"
  key_file: "{srv_key}"
  ca_file: "{ca}"
  verify: true
  verify_and_map: true
}}
accounts {{
  SERVICERADAR: {{
    jetstream: enabled
    users: [
      {{
        user: "CN=serviceradar-core"
        permissions: {{
          publish: {{ allow: [">"] }}
          subscribe: {{ allow: [">"] }}
        }}
      }},
      {{
        user: "CN=serviceradar-gnmi-collector"
        permissions: {{
          publish: {{
            allow: [
              "metrics.v1.*.gnmi.>",
              "events.ocsf.gnmi.v1",
              "serviceradar.control.gnmi.credentials.redeem",
              "serviceradar.control.gnmi.probe_replies.pool-a.*",
              "$KV.gnmi_block_leases.pool.pool-a.block.*",
              "$KV.gnmi_block_leases.pool.pool-a.presence.*",
              "$JS.API.STREAM.INFO.KV_gnmi_block_leases",
              "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-a.block.*",
              "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-a.presence.*",
              "$JS.API.STREAM.INFO.KV_serviceradar-gnmi-desired",
              "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.$KV.serviceradar-gnmi-desired.pool.pool-a.target.*",
              "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired",
              "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired.>",
              "$JS.API.CONSUMER.DELETE.KV_serviceradar-gnmi-desired.>",
              "$JS.FC.KV_serviceradar-gnmi-desired.>"
            ]
            deny: [
              "logs.normalized.>",
              "$KV.serviceradar-gnmi-desired.>",
              "$JS.API.STREAM.CREATE.>",
              "$JS.API.STREAM.UPDATE.>",
              "$JS.API.STREAM.DELETE.>",
              "$JS.API.STREAM.PURGE.>",
              "$SYS.>"
            ]
          }}
          subscribe: {{
            allow: [
              "serviceradar.control.gnmi.probe.pool-a",
              "_INBOX.gnmi-collector.pool-a.>"
            ]
            deny: ["$SYS.>"]
          }}
        }}
      }}
    ]
  }}
}}
"#,
            port = addr.port(),
            store = store_dir.display(),
            srv_cert = srv_cert_path.display(),
            srv_key = srv_key_path.display(),
            ca = ca_path.display(),
        );
        std::fs::write(&conf_path, conf)?;

        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let child = Command::new(bin)
            .args(["-c"])
            .arg(&conf_path)
            .stderr(Stdio::null())
            .spawn()
            .context("start mTLS ACL nats-server")?;
        let mut proc_guard = BrokerChild { child, _dir: dir };

        let nats_url = format!("tls://127.0.0.1:{}", addr.port());
        let core_client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    proc_guard.child.try_wait()?.is_none(),
                    "mTLS nats-server exited during startup"
                );
                let opts = async_nats::ConnectOptions::new()
                    .require_tls(true)
                    .add_root_certificates(ca_path.clone())
                    .add_client_certificate(core_cert_path.clone(), core_key_path.clone());
                if let Ok(c) = opts.connect(&nats_url).await {
                    return Ok::<_, anyhow::Error>(c);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let core_js = jetstream::new(core_client.clone());

        core_js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        core_js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["events.ocsf.gnmi.v1".into()],
                ..Default::default()
            })
            .await?;
        let desired_kv = core_js
            .create_key_value(kv::Config {
                bucket: "serviceradar-gnmi-desired".into(),
                history: 1,
                ..Default::default()
            })
            .await?;
        let lease_kv = core_js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                history: 1,
                ..Default::default()
            })
            .await?;
        lease_kv
            .put("pool.pool-b.block.000", br#"{"other":"pool"}"#.as_slice().into())
            .await?;

        let make_target = |pool_id: &str, uid: &str| DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: pool_id.into(),
            partition_id: "default".into(),
            device_uid: uid.into(),
            connection_mode: TargetConnectMode::DialIn,
            endpoint: "192.0.2.10:6030".into(),
            server_name: None,
            tunnel_target_id: None,
            tls: Some(TlsSpec {
                mode: "verified_tls".into(),
                ..Default::default()
            }),
            ca_pem: None,
            profile: DesiredProfile {
                preset: Some(ProfilePreset::StandardInterface),
                ..Default::default()
            },
            block_id: Some(block_for_device(uid)),
            enabled: true,
            credential_grant: None,
        };
        desired_kv
            .put(
                "pool.pool-a.target.dev-a",
                serde_json::to_vec(&make_target("pool-a", "sr:dev-a"))?.into(),
            )
            .await?;
        desired_kv
            .put(
                "pool.pool-b.target.dev-b",
                serde_json::to_vec(&make_target("pool-b", "sr:dev-b"))?.into(),
            )
            .await?;

        // Core credential redeem responder.
        let mut redeem_sub = core_client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let core_reply_client = core_client.clone();
        let redeem_task = tokio::spawn(async move {
            if let Some(msg) = redeem_sub.next().await
                && let Some(reply) = msg.reply
            {
                assert!(
                    reply.starts_with("_INBOX.gnmi-collector.pool-a."),
                    "expected pool-scoped collector inbox, got {reply}"
                );
                let resp = RedeemedCredential {
                    ok: Some(true),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: Some("grant-acl-1".into()),
                    device_uid: Some("sr:dev-a".into()),
                    endpoint: Some("192.0.2.10:6030".into()),
                    expires_at: None,
                    username: Some("netops".into()),
                    password: Some("synthetic-secret".into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: None,
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(30_000),
                    revoked: false,
                    error: None,
                };
                let _ = core_reply_client
                    .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                    .await;
                let _ = core_reply_client.flush().await;
            }
        });

        let gnmi_cfg = DaemonConfig {
            pool_id: "pool-a".into(),
            replica_id: "rep-acl-1".into(),
            nats_url: nats_url.clone(),
            nats_ca_file: Some(ca_path.to_string_lossy().into_owned()),
            nats_cert_file: Some(gnmi_cert_path.to_string_lossy().into_owned()),
            nats_key_file: Some(gnmi_key_path.to_string_lossy().into_owned()),
            nats_inbox_prefix: Some("_INBOX.gnmi-collector.pool-a".into()),
            ..DaemonConfig::default()
        };

        let gnmi_client =
            serviceradar_gnmi_collector::runtime::connect_nats(&gnmi_cfg, "acl-test").await?;
        let gnmi_js = jetstream::new(gnmi_client.clone());

        // 1. DesiredWatcher binds and reads ONLY pool-a targets via pool-scoped DIRECT.GET.
        let (_watcher, snapshot) =
            serviceradar_gnmi_collector::desired::DesiredWatcher::bind_with_snapshot(
                &gnmi_js,
                "serviceradar-gnmi-desired",
                "pool-a",
            )
            .await?;
        assert_eq!(snapshot.len(), 1);
        assert_eq!(snapshot[0].2.device_uid, "sr:dev-a");

        // 2. PoolKvLeaseClient acquires/renews block lease and presence under pool-a.
        let lease_client = PoolKvLeaseClient::bind(
            &gnmi_js,
            PoolLeaseConfig {
                bucket: "gnmi_block_leases".into(),
                pool_id: "pool-a".into(),
                owner_id: "rep-acl-1".into(),
                ttl: Duration::from_secs(10),
                renew_interval: Duration::from_secs(3),
            },
        )
        .await?;
        let replicas = lease_client.active_replicas("deadbeef", 1).await?;
        assert_eq!(replicas, vec![("deadbeef".to_owned(), 1)]);
        let lease = lease_client.acquire(0).await?;
        let renewed = lease_client.renew(&lease).await?;
        assert_eq!(renewed.fencing_token, lease.fencing_token);

        // 3. Cross-pool lease write/read for pool-b is denied by broker ACL.
        let other_pool_client = PoolKvLeaseClient::bind(
            &gnmi_js,
            PoolLeaseConfig {
                bucket: "gnmi_block_leases".into(),
                pool_id: "pool-b".into(),
                owner_id: "rep-acl-1".into(),
                ttl: Duration::from_secs(10),
                renew_interval: Duration::from_secs(3),
            },
        )
        .await?;
        assert!(other_pool_client.acquire(0).await.is_err());

        // 4. Credential redemption works over custom inbox prefix.
        let (cred, _ttl) = serviceradar_gnmi_collector::credentials::redeem_credential(
            &gnmi_client,
            &serviceradar_gnmi_collector::credentials::RedeemCredentialRequest {
                component_id: "rep-acl-1",
                grant_id: "grant-acl-1",
                device_uid: "sr:dev-a",
                endpoint: "192.0.2.10:6030",
                pool_id: "pool-a",
            },
            Duration::from_secs(3),
        )
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?;
        assert_eq!(cred.username.as_deref(), Some("netops"));

        // 5. jetstream-push Publisher works over mTLS with custom inbox prefix.
        let mut push_cfg = PublisherConfig::plain(addr);
        push_cfg.server_name = Some("localhost".into());
        push_cfg.inbox_prefix = Some("_INBOX.gnmi-collector.pool-a".into());
        push_cfg.tls = Some(jetstream_push::TlsConfig {
            ca_pem: std::fs::read(&ca_path)?,
            client_cert_pem: Some(std::fs::read(&gnmi_cert_path)?),
            client_key_pem: Some(std::fs::read(&gnmi_key_path)?),
            tls_first: false,
            client_config: None,
        });
        let publisher = Publisher::connect(push_cfg)
            .await
            .map_err(|e| anyhow::anyhow!("push connect: {e}"))?;
        let ack = publisher
            .publish_slice(
                b"metrics.v1.b000.gnmi.default.rep-acl-1.dev-a",
                b"metrics",
                None,
                b"acl-msg-1",
                b"payload",
            )
            .await
            .map_err(|e| anyhow::anyhow!("push publish: {e}"))?;
        assert_eq!(ack.sequence, 1);

        // 6. Probe request using dedicated reply subject works without _INBOX.> publish.
        let reply_subject = "serviceradar.control.gnmi.probe_replies.pool-a.tok1";
        let mut reply_sub = core_client.subscribe(reply_subject).await?;
        let probe_sub = gnmi_client
            .queue_subscribe(probe_subject("pool-a"), probe_queue_group("pool-a"))
            .await?;
        core_client.flush().await?;
        gnmi_client.flush().await?;
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let probe_cfg = gnmi_cfg.clone();
        let probe_client = gnmi_client.clone();
        let probe_task = tokio::task::spawn_local(async move {
            serve_probe_requests(&probe_cfg, &probe_client, probe_sub, &mut stop_rx).await
        });
        core_client
            .publish_with_reply(
                probe_subject("pool-a"),
                reply_subject,
                b"{invalid json".as_slice().into(),
            )
            .await?;
        core_client.flush().await?;
        let reply_msg = timeout(Duration::from_secs(3), reply_sub.next())
            .await?
            .context("expected probe reply on dedicated subject")?;
        let _ = stop_tx.send(true);
        let _ = timeout(Duration::from_secs(2), probe_task).await;
        let reply_json: serde_json::Value = serde_json::from_slice(&reply_msg.payload)?;
        assert_eq!(reply_json["error_code"], "invalid_probe_request");

        // 7. Arbitrary _INBOX.> publish and cross-pool probe reply are refused by broker.
        let mut other_inbox_sub = core_client.subscribe("_INBOX.other.1").await?;
        let mut other_pool_reply_sub = core_client
            .subscribe("serviceradar.control.gnmi.probe_replies.pool-b.tok1")
            .await?;
        core_client.flush().await?;
        let _ = gnmi_client
            .publish("_INBOX.other.1", b"forged".as_slice().into())
            .await;
        let _ = gnmi_client
            .publish(
                "serviceradar.control.gnmi.probe_replies.pool-b.tok1",
                b"forged".as_slice().into(),
            )
            .await;
        let _ = gnmi_client.flush().await;
        assert!(
            timeout(Duration::from_millis(200), other_inbox_sub.next())
                .await
                .is_err(),
            "broker must deny collector publish to arbitrary _INBOX.>"
        );
        assert!(
            timeout(Duration::from_millis(200), other_pool_reply_sub.next())
                .await
                .is_err(),
            "broker must deny collector publish to another pool's probe reply"
        );

        redeem_task.abort();
        Ok(())
    }))
    .await?
}
