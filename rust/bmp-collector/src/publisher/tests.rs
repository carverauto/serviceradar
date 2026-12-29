use super::*;

pub(super) const GIB: i64 = 1024 * 1024 * 1024;

pub(super) fn collector_config(max_bytes: i64, replicas: usize) -> Config {
    serde_json::from_value(serde_json::json!({
        "nats_url": "nats://nats.example.com:4222",
        "stream_max_bytes": max_bytes,
        "stream_replicas": replicas,
    }))
    .expect("valid synthetic config")
}

#[tokio::test]
async fn publisher_clones_share_message_and_serialized_byte_budgets() {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut reader = BufReader::new(socket);
                if reader
                    .get_mut()
                    .write_all(b"INFO {\"server_id\":\"synthetic\",\"version\":\"2.10.0\",\"proto\":1,\"host\":\"127.0.0.1\",\"port\":4222,\"headers\":true,\"max_payload\":1048576}\r\n")
                    .await
                    .is_err()
                {
                    return;
                }
                let mut sid = String::new();
                loop {
                    let mut line = String::new();
                    match reader.read_line(&mut line).await {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {}
                    }
                    let fields: Vec<_> = line.split_whitespace().collect();
                    match fields.first().copied() {
                        Some("PING") => {
                            if reader.get_mut().write_all(b"PONG\r\n").await.is_err() {
                                break;
                            }
                        }
                        Some("SUB") => sid = fields.last().unwrap().to_string(),
                        Some("HPUB") | Some("PUB") => {
                            let length: usize = fields.last().unwrap().parse().unwrap();
                            let mut payload = vec![0; length + 2];
                            if reader.read_exact(&mut payload).await.is_err() {
                                break;
                            }
                            let ack = r#"{"stream":"ARANCINI_CAUSAL","seq":1}"#;
                            let response =
                                format!("MSG {} {} {}\r\n{}\r\n", fields[2], sid, ack.len(), ack);
                            if reader
                                .get_mut()
                                .write_all(response.as_bytes())
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                        _ => {}
                    }
                }
            });
        }
    });
    let client = async_nats::connect(format!("nats://{address}"))
        .await
        .unwrap();
    let push_cfg = jetstream_push::PublisherConfig::plain(address);
    let push = PushClient::connect(
        PushClientOptions::from_publisher_configs("bmp-test-push", vec![push_cfg]).unwrap(),
    )
    .await
    .unwrap();
    let mut config = collector_config(GIB, 1);
    config.publish_messages_per_second = 1;
    let config = Arc::new(config);
    let publisher = Publisher {
        config: config.clone(),
        js: jetstream::new(client),
        dispatch: PublishDispatcher::new(
            None,
            push.clone(),
            config.stream_name.as_str(),
            config.nats_domain.as_deref().map(Arc::from),
            Duration::from_millis(config.publish_timeout_ms),
            config.publish_messages_per_second,
            config.publish_bytes_per_second,
        ),
    };
    let route = Update {
        peer_type: 0,
        peer_distinguisher: 0,
        time_received_ns: chrono::DateTime::from_timestamp(1_893_456_000, 0).unwrap(),
        time_bmp_header_ns: chrono::DateTime::from_timestamp(1_893_456_000, 0).unwrap(),
        router_addr: "192.0.2.1".parse().unwrap(),
        router_port: 11019,
        peer_addr: "192.0.2.2".parse().unwrap(),
        peer_bgp_id: "192.0.2.2".parse().unwrap(),
        peer_asn: 64512,
        is_post_policy: false,
        is_adj_rib_out: false,
        synthetic: false,
        prefix_addr: "192.0.2.0".parse().unwrap(),
        prefix_len: 24,
        announced: true,
        attrs: Arc::new(arancini_lib::update::UpdateAttributes::default()),
        path_id: None,
    };
    publisher.send_route_update(route.clone()).await.unwrap();
    publisher.dispatch.budget.lock().unwrap().since = Instant::now();
    assert!(
        tokio::time::timeout(
            Duration::from_millis(20),
            publisher.clone().send_route_update(route.clone())
        )
        .await
        .is_err(),
        "clone bypassed the message budget"
    );
    publisher.dispatch.budget.lock().unwrap().since -= Duration::from_secs(1);
    publisher
        .clone()
        .send_route_update(route.clone())
        .await
        .unwrap();
    let mut byte_config = (*config).clone();
    byte_config.publish_messages_per_second = 10;
    byte_config.publish_bytes_per_second = encoding::encode(&route).unwrap().len() as u64;
    let bytes_publisher = Publisher {
        config: Arc::new(byte_config.clone()),
        js: publisher.js.clone(),
        dispatch: PublishDispatcher::new(
            None,
            publisher.dispatch.push.clone(),
            byte_config.stream_name.as_str(),
            byte_config.nats_domain.as_deref().map(Arc::from),
            Duration::from_millis(byte_config.publish_timeout_ms),
            byte_config.publish_messages_per_second,
            byte_config.publish_bytes_per_second,
        ),
    };
    bytes_publisher
        .send_route_update(route.clone())
        .await
        .unwrap();
    bytes_publisher.dispatch.budget.lock().unwrap().since = Instant::now();
    assert!(
        tokio::time::timeout(
            Duration::from_millis(20),
            bytes_publisher.clone().send_route_update(route.clone())
        )
        .await
        .is_err(),
        "clone bypassed the byte budget"
    );
    bytes_publisher.dispatch.budget.lock().unwrap().since -= Duration::from_secs(1);
    bytes_publisher
        .clone()
        .send_route_update(route)
        .await
        .unwrap();
    server.abort();
}

/// An existing `ARANCINI_CAUSAL` as another writer (or an older release) left it.
#[test]
fn peer_and_router_subjects_encode_router_ip_and_peer_asn() {
    let v4: IpAddr = "192.0.2.10".parse().unwrap();
    let v4_mapped: IpAddr = "::ffff:192.0.2.10".parse().unwrap();
    let v6: IpAddr = "2001:db8::1".parse().unwrap();

    assert_eq!(
        subject_for_peer_event("arancini.peers", v4, 64500),
        "arancini.peers.v4_192_0_2_10.64500"
    );
    assert_eq!(
        subject_for_peer_event("arancini.peers", v4_mapped, 64500),
        "arancini.peers.v4_192_0_2_10.64500"
    );
    assert_eq!(
        subject_for_peer_event("arancini.peers", v6, 65001),
        "arancini.peers.v6_2001_db8_0_0_0_0_0_1.65001"
    );
    assert_eq!(
        subject_for_router_event("arancini.routers", v4),
        "arancini.routers.v4_192_0_2_10"
    );
    assert_eq!(
        subject_for_router_event("arancini.routers", v6),
        "arancini.routers.v6_2001_db8_0_0_0_0_0_1"
    );
}

mod concurrent {
    use super::{Config, Duration, GIB, Instant, PublishBudget, Result, collector_config};
    use loom::sync::{Arc, Mutex};
    use loom::thread;

    // Same reservation critical section, with Loom's scheduling points.
    mod admission {
        include!("admission.rs");
    }

    #[test]
    fn simultaneous_frames_share_one_message_and_byte_window() {
        loom::model(|| {
            let mut cfg = collector_config(GIB, 1);
            cfg.publish_messages_per_second = 2;
            cfg.publish_bytes_per_second = 100;
            let cfg = Arc::new(cfg);
            let start = Instant::now();
            let budget = Arc::new(Mutex::new(PublishBudget {
                since: start,
                messages: 0,
                bytes: 0,
            }));
            let workers = [60u64, 60].map(|size| {
                let cfg = cfg.clone();
                let budget = budget.clone();
                thread::spawn(move || admission::reserve(&budget, size, &cfg, || start).unwrap())
            });
            let mut waits = workers.map(|worker| worker.join().unwrap());
            waits.sort();
            assert_eq!(waits, [Duration::ZERO, Duration::from_secs(1)]);
            assert_eq!(
                admission::reserve(&budget, 40, &cfg, || start).unwrap(),
                Duration::ZERO
            );
            assert_eq!(
                admission::reserve(&budget, 1, &cfg, || start).unwrap(),
                Duration::from_secs(1)
            );
            assert_eq!(
                admission::reserve(&budget, 100, &cfg, || start + Duration::from_secs(1)).unwrap(),
                Duration::ZERO
            );
        });
    }
}

#[tokio::test]
async fn pending_cmd_expires_promptly_when_active_drains_after_queue_full() {
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
    let addr = listener.local_addr().expect("addr");
    let (_stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
    std::thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let _ = stream.write_all(
                b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
            );
            let _ = stream.flush();
            let mut reader = BufReader::new(stream.try_clone().expect("clone"));
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 0 {
                if line.trim().starts_with("PING") {
                    let _ = stream.write_all(b"PONG\r\n");
                    let _ = stream.flush();
                    break;
                }
                line.clear();
            }
            let _ = stop_rx.recv();
        }
    });

    let mut cfg = jetstream_push::PublisherConfig::plain(addr);
    cfg.max_in_flight = 64;
    cfg.write_buf_capacity = 512;
    cfg.ack_timeout = Duration::from_secs(10);

    let push = PushClient::connect(
        PushClientOptions::from_publisher_configs("bmp-test-stalled", vec![cfg]).unwrap(),
    )
    .await
    .expect("connect stalled server");

    let large = bytes::Bytes::from(vec![b'x'; 256 * 1024]);
    let mut handles = Vec::new();
    for i in 0..32u32 {
        let p = push.clone();
        let payload = large.clone();
        handles.push(tokio::spawn(async move {
            let id = format!("msg-{i:04}");
            p.publish(
                b"bmp.raw.test",
                b"BMP_EVENTS",
                None,
                id.as_bytes(),
                &[],
                payload,
                Duration::from_millis(80 + u64::from(i) * 5),
            )
            .await
        }));
    }

    let results = tokio::time::timeout(Duration::from_secs(3), async {
        let mut out = Vec::with_capacity(handles.len());
        for h in handles {
            out.push(h.await.expect("join"));
        }
        out
    })
    .await
    .expect("pending_cmd stalled past 3s instead of timing out promptly");

    assert!(
        results
            .iter()
            .all(|r| matches!(r, Err(err) if err.kind == jetstream_push::PushErrorKind::Timeout)),
        "expected all stalled publishes to fail with Timeout, got {results:?}"
    );
}
