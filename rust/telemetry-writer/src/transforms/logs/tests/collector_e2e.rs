//! Use the receiver executable and a disposable JetStream. Feed the bytes
//! fetched from the work queue straight to the Rust writer.

use super::*;
use crate::test_nats::{Proc, start_nats, test_binary};
use async_nats::jetstream::stream::{Config, DiscardPolicy, RetentionPolicy};
use std::{fs, net::UdpSocket, process::Command, time::Duration};
use tokio::time::{sleep, timeout};

pub(super) fn link_down() -> Vec<u8> {
    // Build a synthetic SNMPv2c linkDown trap carrying snmpTrapCommunity (must be withheld).
    let mut vb_list = Vec::new();
    let elem = |tag: u8, content: &[u8]| -> Vec<u8> {
        let mut out = vec![tag];
        if content.len() < 128 {
            out.push(content.len() as u8);
        } else {
            out.push(0x81);
            out.push(content.len() as u8);
        }
        out.extend_from_slice(content);
        out
    };
    let vb = |oid: &[u8], tag: u8, val: &[u8]| -> Vec<u8> {
        let mut inner = elem(0x06, oid);
        inner.extend_from_slice(&elem(tag, val));
        elem(0x30, &inner)
    };
    vb_list.extend_from_slice(&vb(&[0x2b, 6, 1, 2, 1, 1, 3, 0], 0x43, &[0x10, 0x92]));
    vb_list.extend_from_slice(&vb(
        &[0x2b, 6, 1, 6, 3, 1, 1, 4, 1, 0],
        0x06,
        &[0x2b, 6, 1, 6, 3, 1, 1, 5, 3],
    ));
    vb_list.extend_from_slice(&vb(&[0x2b, 6, 1, 6, 3, 18, 1, 4, 0], 0x04, b"secret-comm"));
    vb_list.extend_from_slice(&vb(&[0x2b, 6, 1, 2, 1, 31, 1, 1, 1, 1, 7], 0x04, b"eth7"));
    vb_list.extend_from_slice(&vb(&[0x2b, 6, 1, 2, 1, 2, 2, 1, 8, 7], 0x02, &[2]));
    let mut pdu = Vec::new();
    pdu.extend_from_slice(&elem(0x02, &[1]));
    pdu.extend_from_slice(&elem(0x02, &[0]));
    pdu.extend_from_slice(&elem(0x02, &[0]));
    pdu.extend_from_slice(&elem(0x30, &vb_list));
    let mut msg_inner = Vec::new();
    msg_inner.extend_from_slice(&elem(0x02, &[1]));
    msg_inner.extend_from_slice(&elem(0x04, b"hdr-secret"));
    msg_inner.extend_from_slice(&elem(0xa7, &pdu));
    elem(0x30, &msg_inner)
}

#[tokio::test]
async fn udp_trap_into_jetstream_into_log_row() {
    let server = start_nats().await;
    let stream = server
        .js
        .create_stream(Config {
            name: "SNMP_TRAPS".into(),
            subjects: vec!["traps.snmp.v1.>".into()],
            retention: RetentionPolicy::WorkQueue,
            discard: DiscardPolicy::New,
            max_bytes: 1024 * 1024,
            ..Default::default()
        })
        .await
        .unwrap();
    let state = tempfile::tempdir().unwrap();
    let bind = UdpSocket::bind("127.0.0.1:0").unwrap();
    let address = bind.local_addr().unwrap();
    let sender = UdpSocket::bind("127.0.0.1:0").unwrap();
    let config = state.path().join("trapd.json");
    fs::write(
        &config,
        serde_json::to_vec(&serde_json::json!({
            "listen_addr": address.to_string(), "nats_url": server.url,
            "state_dir": state.path(), "partition": "site.east", "workers": 1,
        }))
        .unwrap(),
    )
    .unwrap();
    drop(bind);
    let mut receiver = Proc(
        Command::new(test_binary("TRAPD_BIN"))
            .arg("--config")
            .arg(config)
            .spawn()
            .unwrap(),
    );
    let packet = link_down();
    let raw = timeout(Duration::from_secs(12), async {
        loop {
            if let Some(status) = receiver.0.try_wait().unwrap() {
                panic!("trapd exited before publishing: {status}");
            }
            sender.send_to(&packet, address).unwrap();
            sleep(Duration::from_millis(100)).await;
            if let Ok(raw) = stream.get_raw_message(1).await {
                break raw;
            }
        }
    })
    .await
    .expect("no batch arrived in SNMP_TRAPS");
    assert!(raw.subject.starts_with("traps.snmp.v1.site_2eeast.b"));
    assert!(raw.headers.get("Nats-Msg-Id").is_some());
    let mut m = msg(raw.subject.as_str(), &raw.payload);
    m.log_schema = raw.headers.get("Sr-Log-Schema").map(|v| v.as_str());
    let mut sinks = ndjson_sinks();
    assert_eq!(run(&m, &mut sinks), TransformOutcome::Stored);
    let records = rows(&sinks, TableId::Logs);
    assert!(!records.is_empty());
    for row in records {
        assert_eq!(row["source_ip"], "127.0.0.1");
        assert_eq!(row["ingest_partition"], "site.east");
        assert_eq!(
            row["attributes"]["snmp"]["trap"]["oid"],
            "1.3.6.1.6.3.1.1.5.3"
        );
        let text = row.to_string();
        assert!(!text.contains("secret-comm") && !text.contains("hdr-secret"));
    }
}

#[tokio::test]
async fn udp_syslog_before_rules_into_jetstream_into_log_row() {
    let server = start_nats().await;
    let stream = server
        .js
        .create_stream(Config {
            name: "events".into(),
            subjects: vec!["logs.normalized.syslog".into()],
            ..Default::default()
        })
        .await
        .unwrap();
    let state = tempfile::tempdir().unwrap();
    let bind = UdpSocket::bind("127.0.0.1:0").unwrap();
    let address = bind.local_addr().unwrap();
    let sender = UdpSocket::bind("127.0.0.1:0").unwrap();
    let pipeline = state.path().join("flowgger.toml");
    fs::write(
        &pipeline,
        format!(
            r#"[input]
type = "udp"
listen = "{address}"
format = "auto"

[output]
type = "nats"
partition = "site-east"
nats_url = "{}"
nats_batch_max_age_ms = 10
"#,
            server.url
        ),
    )
    .unwrap();
    let config = state.path().join("collector.toml");
    fs::write(
        &config,
        format!(
            r#"[flowgger]
enabled = true
config_file = "{}"
[otel]
enabled = false
[health]
listen_addr = "127.0.0.1:0"
"#,
            pipeline.display()
        ),
    )
    .unwrap();
    drop(bind);
    let mut receiver = Proc(
        Command::new(test_binary("LOG_COLLECTOR_BIN"))
            .arg("--config")
            .arg(config)
            .env("CONFIG_SOURCE", "file")
            .spawn()
            .unwrap(),
    );
    let raw = timeout(Duration::from_secs(12),async {
        loop{
            if let Some(status)=receiver.0.try_wait().unwrap(){
                panic!("log collector exited before publishing: {status}");
            }
            sender.send_to(b"<134>1 2001-01-01T00:00:00Z host01.example.com net-test 12 - - synthetic syslog record",address).unwrap();
            sleep(Duration::from_millis(80)).await;
            if let Ok(raw)=stream.get_raw_message(1).await { break raw; }
        }
    }).await.expect("no syslog batch arrived in events");
    assert_eq!(raw.subject.as_str(), "logs.normalized.syslog");
    assert_eq!(
        raw.headers.get("Content-Type").unwrap().as_str(),
        "application/x-protobuf"
    );
    assert!(raw.headers.get("Nats-Msg-Id").is_some());
    assert!(raw.headers.get("Sr-Ruleset-Id").is_none());
    let mut m = msg(raw.subject.as_str(), &raw.payload);
    m.log_schema = raw.headers.get("Sr-Log-Schema").map(|v| v.as_str());
    let mut sinks = ndjson_sinks();
    assert_eq!(run(&m, &mut sinks), TransformOutcome::Stored);
    let records = rows(&sinks, TableId::Logs);
    assert!(!records.is_empty());
    for row in records {
        assert_eq!(row["body"], "synthetic syslog record");
        assert_eq!(row["source_ip"], "127.0.0.1");
        assert_eq!(row["service_name"], "net-test");
        assert_eq!(
            row["resource_attributes"]["host.name"],
            "host01.example.com"
        );
        assert_eq!(row["severity_number"], 9);
        assert_eq!(row["attributes"]["_syslog_format"], "rfc5424");
        assert_eq!(row["attributes"]["_syslog_timestamp_fallback"], true);
        assert_eq!(row["attributes"]["_remote_addr"], "site-east:127.0.0.1");
    }

    let mut next_seq = 2u64;
    let blank_row = timeout(Duration::from_secs(12), async {
        loop {
            if let Some(status) = receiver.0.try_wait().unwrap() {
                panic!("log collector exited before publishing blank-host record: {status}");
            }
            sender
                .send_to(
                    b"<134>1 2001-01-01T00:00:00Z - net-test 12 - - blank host syslog record",
                    address,
                )
                .unwrap();
            sleep(Duration::from_millis(80)).await;
            while let Ok(raw) = stream.get_raw_message(next_seq).await {
                next_seq += 1;
                let mut m = msg(raw.subject.as_str(), &raw.payload);
                m.log_schema = raw.headers.get("Sr-Log-Schema").map(|v| v.as_str());
                let mut sinks = ndjson_sinks();
                assert_eq!(run(&m, &mut sinks), TransformOutcome::Stored);
                if let Some(row) = rows(&sinks, TableId::Logs)
                    .into_iter()
                    .find(|r| r["body"] == "blank host syslog record")
                {
                    return row;
                }
            }
        }
    })
    .await
    .expect("no blank-host syslog batch arrived in events");
    assert_eq!(blank_row["source_ip"], "127.0.0.1");
    assert_eq!(blank_row["service_name"], "net-test");
    assert_eq!(blank_row["resource_attributes"].get("host.name"), None);
}
