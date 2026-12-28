//! Core provisions the leaf work queue through its domain and receives
//! a batch published during a disconnect.
use super::*;
use async_nats::jetstream::stream::{DiscardPolicy, RetentionPolicy};

fn trap_config() -> stream::Config {
    stream::Config {
        name: "SNMP_TRAPS".into(),
        subjects: vec!["traps.snmp.v1.>".into()],
        max_bytes: 4 * 1024 * 1024,
        retention: RetentionPolicy::WorkQueue,
        discard: DiscardPolicy::New,
        ..Default::default()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn core_provisions_a_trap_queue_across_the_leaf_link() {
    let bin = nats_server_bin();

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let hub_store = root.join("hub-js");
    let leaf_store = root.join("leaf-js");
    fs::create_dir_all(&hub_store).unwrap();
    fs::create_dir_all(&leaf_store).unwrap();

    let hub_cfg = root.join("hub.conf");
    write_hub_config(&hub_cfg, &hub_store);

    let (_hub_proc, hub_client, _hub_client_port, hub_leaf_port) =
        spawn_and_connect(&bin, &hub_cfg, &root.join("hub"), true).await;
    let hub_leaf_port = hub_leaf_port.expect("hub must report leafnode listen port");
    let hub_js = async_nats::jetstream::new(hub_client.clone());

    let leaf_cfg = root.join("leaf.conf");
    write_leaf_config(&leaf_cfg, hub_leaf_port, &leaf_store);

    let (up, up_client, _, _) =
        spawn_and_connect(&bin, &leaf_cfg, &root.join("leaf-up"), false).await;
    let remote = async_nats::jetstream::with_domain(hub_client.clone(), EDGE_DOMAIN);
    let deadline = Instant::now() + Duration::from_secs(12);
    loop {
        match remote.create_stream(trap_config()).await {
            Ok(_) => break,
            Err(e) => {
                assert!(
                    Instant::now() < deadline,
                    "hub cannot provision queue on leaf: {e:?}"
                );
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
    let mut destination = hub_js
        .create_stream(stream::Config {
            sources: Some(vec![Source {
                name: "SNMP_TRAPS".into(),
                external: Some(External {
                    api_prefix: format!("$JS.{EDGE_DOMAIN}.API"),
                    delivery_prefix: None,
                }),
                ..Default::default()
            }]),
            ..trap_config()
        })
        .await
        .unwrap();
    drop(up_client);
    drop(up);
    write_leaf_config(&leaf_cfg, UNREACHABLE_PORT, &leaf_store);
    let (offline, offline_client, _, _) =
        spawn_and_connect(&bin, &leaf_cfg, &root.join("leaf-down"), false).await;
    let local = async_nats::jetstream::with_domain(offline_client.clone(), EDGE_DOMAIN);
    let mut headers = async_nats::HeaderMap::new();
    headers.insert("Sr-Log-Schema", "otlp-normalized-v1");
    headers.insert("Nats-Msg-Id", "trapd-synthetic-1");
    let packet = zstd::encode_all(synthetic_batch(1).encode().as_slice(), 1).unwrap();
    let ack = local
        .publish_with_headers("traps.snmp.v1.example.b003", headers, packet.clone().into())
        .await
        .unwrap()
        .await
        .unwrap();
    assert_eq!(ack.stream, "SNMP_TRAPS");
    assert_eq!(destination.info().await.unwrap().state.messages, 0);
    drop(local);
    drop(offline_client);
    drop(offline);
    write_leaf_config(&leaf_cfg, hub_leaf_port, &leaf_store);
    let (_online, _online_client, _, _) =
        spawn_and_connect(&bin, &leaf_cfg, &root.join("leaf-again"), false).await;
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let info = destination.info().await.unwrap();
        if info.state.messages == 1 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "no trap on hub, sources: {:?}",
            info.sources
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let batch = destination.get_raw_message(1).await.unwrap();
    assert_eq!(batch.subject.as_str(), "traps.snmp.v1.example.b003");
    assert_eq!(batch.payload.as_ref(), packet);
    assert_eq!(
        batch.headers.get("Sr-Log-Schema").unwrap().as_str(),
        "otlp-normalized-v1"
    );
}
