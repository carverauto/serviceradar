use super::*;
use crate::decoder::wire::{trap_v2c, varbind, vendor_oid};
use serde_json::Value;
use std::cell::Cell;
use tokio::sync::mpsc;

/// The largest UDP payload over IPv4.
const LARGEST_DATAGRAM: usize = 65_507;

fn trap(text: &[u8]) -> Vec<u8> {
    trap_v2c(&[varbind(&vendor_oid(&[1]), 0x04, text)])
}

/// Sends the datagrams and one more trap to a receiver, and returns what it
/// published before that last trap. The first `failures` publishes fail.
async fn receive(datagrams: &[Vec<u8>], failures: usize, counters: &Counters) -> Vec<Value> {
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let sender = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let address = socket.local_addr().unwrap();
    for datagram in datagrams.iter().chain([&trap(b"the end")]) {
        let sent = sender.send_to(datagram, address).await.unwrap();
        assert_eq!(sent, datagram.len());
    }

    let (publisher, mut published) = mpsc::unbounded_channel();
    let failures = Cell::new(failures);
    let running = run(&socket, counters, async |payload| {
        if let Some(left) = failures.get().checked_sub(1) {
            failures.set(left);
            anyhow::bail!("the broker is away");
        }
        publisher.send(payload)?;
        Ok(())
    });
    let until_the_end = async {
        let mut messages = Vec::new();
        loop {
            let message: Value = serde_json::from_slice(&published.recv().await.unwrap()).unwrap();
            if message["varbinds"][0]["value"] == "OCTET STRING: the end" {
                return messages;
            }
            messages.push(message);
        }
    };
    tokio::select! {
        ended = running => panic!("reception ended: {ended:?}"),
        messages = until_the_end => messages,
    }
}

#[tokio::test]
async fn bad_datagrams_and_failed_publishes_are_counted_and_reception_continues() {
    let counters = Counters::default();

    let messages = receive(
        &[
            Vec::new(),
            b"not SNMP".to_vec(),
            trap(b"first"),
            trap(b"second"),
        ],
        1,
        &counters,
    )
    .await;

    assert_eq!(messages.len(), 1);
    assert_eq!(messages[0]["varbinds"][0]["value"], "OCTET STRING: second");
    assert_eq!(
        counters.to_string(),
        "received: 5, malformed: 2, published: 2, failed: 1"
    );
}

#[tokio::test]
async fn the_largest_datagram_is_decoded_completely() {
    let oid = vendor_oid(&[1]);
    let last = varbind(&oid, 0x04, b"the last varbind");
    let mut varbinds = vec![varbind(&oid, 0x04, &[b'x'; 1000]); 60];
    varbinds.push(last);
    // The first varbind grows to fill the datagram.
    let missing = LARGEST_DATAGRAM - trap_v2c(&varbinds).len();
    varbinds[0] = varbind(&oid, 0x04, &vec![b'x'; 1000 + missing]);
    let datagram = trap_v2c(&varbinds);
    assert_eq!(datagram.len(), LARGEST_DATAGRAM);

    let messages = receive(&[datagram], 0, &Counters::default()).await;

    assert_eq!(messages.len(), 1);
    let received = messages[0]["varbinds"].as_array().unwrap();
    assert_eq!(received.len(), varbinds.len());
    assert_eq!(
        received.last().unwrap()["value"],
        "OCTET STRING: the last varbind"
    );
    assert!(messages[0]["attributes"]["snmp"].get("partial").is_none());
}
