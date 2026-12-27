use std::time::Duration;

use async_nats::jetstream::consumer;
use futures::StreamExt;
use prost::Message;
use serviceradar_telemetry_proto::FlushNotification;
use serviceradar_telemetry_writer::tables::DatasetId;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::harness::{publish_and_ack, run_worker, start_nats, wait_until_drained};

async fn send(socket: &mut TcpStream, tag: u8, body: &[u8]) {
    socket.write_u8(tag).await.unwrap();
    socket.write_u32(body.len() as u32 + 4).await.unwrap();
    socket.write_all(body).await.unwrap();
}

async fn body(socket: &mut TcpStream) -> Vec<u8> {
    let len = socket.read_u32().await.unwrap();
    let mut data = vec![0; len as usize - 4];
    socket.read_exact(&mut data).await.unwrap();
    data
}

fn devices(mut copy: &[u8]) -> Vec<String> {
    use bytes::Buf;
    assert_eq!(copy.copy_to_bytes(19).as_ref(), b"PGCOPY\n\xff\r\n\0\0\0\0\0\0\0\0\0");
    let mut keys = vec![];
    loop {
        let fields = copy.get_i16();
        if fields == -1 {
            assert!(copy.is_empty());
            return keys;
        }
        assert_eq!(fields, 11);
        for field in 0..fields {
            let len = copy.get_i32();
            if len >= 0 {
                let value = copy.copy_to_bytes(len as usize);
                if field == 0 {
                    keys.push(String::from_utf8(value.to_vec()).unwrap());
                }
            }
        }
    }
}

async fn transaction(socket: &mut TcpStream) -> Vec<u8> {
    assert_eq!(&body(socket).await[..4], &[0, 3, 0, 0]);
    send(socket, b'R', &[0; 4]).await;
    send(socket, b'Z', b"I").await;
    let mut stage = 0;
    let mut copy = Vec::new();
    let mut inserting = false;
    let mut copying = false;
    loop {
        let tag = socket.read_u8().await.unwrap();
        let data = body(socket).await;
        match tag {
            b'Q' => {
                let sql = std::str::from_utf8(&data).unwrap();
                let command = match stage {
                    0 => "START TRANSACTION",
                    1 => "SET LOCAL ROLE serviceradar_telemetry_writer",
                    2 => "CREATE TEMP TABLE",
                    5 => {
                        assert_eq!(sql, "COMMIT\0");
                        return copy;
                    }
                    _ => panic!("unexpected SQL {sql}"),
                };
                assert!(sql.starts_with(command), "{sql}");
                stage += 1;
                send(socket, b'C', format!("{command}\0").as_bytes()).await;
                send(socket, b'Z', b"T").await;
            }
            b'P' => {
                let sql = std::str::from_utf8(data.split(|&b| b == 0).nth(1).unwrap()).unwrap();
                inserting = stage == 4;
                if inserting {
                    assert!(sql.starts_with("INSERT INTO ") && sql.contains("ON CONFLICT")
                        && sql.ends_with("DO NOTHING RETURNING device_uid::text"), "{sql}");
                } else {
                    assert_eq!(stage, 3);
                    assert!(sql.starts_with("COPY ") && sql.ends_with("FROM STDIN WITH (FORMAT binary)"));
                }
                send(socket, b'1', &[]).await;
            }
            b'D' => {
                send(socket, b't', &[0, 0]).await;
                if inserting {
                    send(socket, b'T', b"\0\x01device_uid\0\0\0\0\0\0\0\0\0\0\x19\xff\xff\xff\xff\xff\xff\0\0").await;
                } else {
                    send(socket, b'n', &[]).await;
                }
            }
            b'B' => send(socket, b'2', &[]).await,
            b'E' if inserting => {
                let keys = devices(&copy);
                assert_eq!(keys, ["fixture-old", "fixture-new"]);
                for key in keys.iter().filter(|k| k.as_str() != "fixture-old") {
                    let mut row = vec![0, 1];
                    row.extend_from_slice(&(key.len() as u32).to_be_bytes());
                    row.extend_from_slice(key.as_bytes());
                    send(socket, b'D', &row).await;
                }
                send(socket, b'C', b"INSERT 0 1\0").await;
                stage = 5;
            }
            b'E' => {
                copying = true;
                let mut formats = vec![1, 0, 11];
                for _ in 0..11 { formats.extend_from_slice(&[0, 1]); }
                send(socket, b'G', &formats).await;
            }
            b'd' => copy.extend_from_slice(&data),
            b'c' => {
                send(socket, b'C', b"COPY 2\0").await;
                copying = false;
                stage = 4;
            }
            b'C' => send(socket, b'3', &[]).await,
            b'S' if copying => {}
            b'S' => send(socket, b'Z', b"T").await,
            b'H' => {}
            _ => panic!("unexpected PostgreSQL frame {tag}"),
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn failed_commit_replays_copy_and_notifies_only_inserts() {
    let nats = start_nats().await;
    let pg = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut notifications = nats.client.subscribe("notify.v1.device_availability_transitions").await.unwrap();
    let worker = run_worker(&nats, &pg.local_addr().unwrap().to_string(),
        DatasetId::AvailabilityTransitions).await;
    for device in ["fixture-old", "fixture-new"] {
        publish_and_ack(&nats.js, "availability.transitions.default", serde_json::json!({
            "device_uid": device, "changed_at": "2026-01-15T12:00:08Z",
            "from_state": "available", "to_state": "unavailable"
        }).to_string()).await;
    }
    let mut consumer = worker.stream.get_consumer::<consumer::pull::Config>(&worker.durable).await.unwrap();
    tokio::time::timeout(Duration::from_secs(20), async {
        let mut first = None;
        for retry in [false, true] {
            let (mut socket, _) = pg.accept().await.unwrap();
            socket.set_nodelay(true).unwrap();
            let copy = transaction(&mut socket).await;
            assert!(tokio::time::timeout(Duration::from_millis(100), notifications.next()).await.is_err());
            assert_eq!(consumer.info().await.unwrap().num_ack_pending, 2);
            if !retry {
                first = Some(copy);
                continue;
            }
            assert_eq!(Some(copy), first);
            send(&mut socket, b'C', b"COMMIT\0").await;
            send(&mut socket, b'Z', b"I").await;
            let msg = notifications.next().await.unwrap();
            let note = FlushNotification::decode(msg.payload).unwrap();
            assert_eq!(note.row_count, 1);
            assert_eq!(serde_json::from_str::<serde_json::Value>(&note.summary_json).unwrap(),
                serde_json::json!({"device_uids": ["fixture-new"]}));
            wait_until_drained(&nats.client, &worker.stream, &worker.durable, Duration::from_secs(5)).await;
        }
    }).await.unwrap();
}
