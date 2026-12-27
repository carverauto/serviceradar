use snmp_trap::{Batch, Batcher, Block};
use std::net::{IpAddr, Ipv4Addr};
use std::time::Duration;

const START: Duration = Duration::from_secs(1000);

fn source(host: u8) -> IpAddr {
    Ipv4Addr::new(192, 0, 2, host).into()
}

/// Takes every batch that is closed at this time.
fn drain(batcher: &mut Batcher, now: Duration) -> Vec<Batch> {
    std::iter::from_fn(|| batcher.next_sealed(now)).collect()
}

/// Two hosts in one block and a third in another.
fn hosts() -> [IpAddr; 3] {
    let first = source(1);
    let in_block = |same: bool| {
        (2..=255)
            .map(source)
            .find(move |&host| (Block::of(host) == Block::of(first)) == same)
            .unwrap()
    };
    [first, in_block(true), in_block(false)]
}

#[test]
fn a_batch_holds_one_block_in_arrival_order() {
    let [first, same_block, other_block] = hosts();
    let mut batcher = Batcher::new();
    let down = batcher.push(first, b"down;", START);
    let other = batcher.push(other_block, b"other;", START);
    assert_eq!(batcher.push(same_block, b"cold;", START), down);
    assert_eq!(batcher.push(first, b"up;", START), down);
    assert!(drain(&mut batcher, START).is_empty());

    batcher.seal_all();
    let batches = drain(&mut batcher, START);
    assert_eq!(batches.len(), 2);
    for batch in batches {
        if batch.id == down {
            assert_eq!(batch.block, Block::of(first));
            assert_eq!(batch.bytes, b"down;cold;up;");
            assert_eq!(batch.records, 3);
        } else {
            assert_eq!(batch.id, other);
            assert_eq!(batch.block, Block::of(other_block));
            assert_eq!(batch.bytes, b"other;");
            assert_eq!(batch.records, 1);
        }
    }
}

#[test]
fn a_batch_closes_at_256_records() {
    let mut batcher = Batcher::new();
    for _ in 1..256 {
        batcher.push(source(1), b"r", START);
    }
    assert!(batcher.next_sealed(START).is_none());

    let last = batcher.push(source(1), b"r", START);
    let batch = batcher.next_sealed(START).unwrap();
    assert_eq!((batch.id, batch.records), (last, 256));
    assert_ne!(batcher.push(source(1), b"r", START), last);
}

#[test]
fn a_batch_never_grows_over_256_kib() {
    let mut batcher = Batcher::new();
    let first = batcher.push(source(1), &[1; 200 * 1024], START);
    // Exactly full.
    assert_eq!(batcher.push(source(1), &[2; 56 * 1024], START), first);
    let batch = batcher.next_sealed(START).unwrap();
    assert_eq!(batch.bytes.len(), 256 * 1024);

    let second = batcher.push(source(1), &[3; 200 * 1024], START);
    let third = batcher.push(source(1), &[4; 56 * 1024 + 1], START);
    assert_ne!(second, third);
    let batches = drain(&mut batcher, START);
    assert_eq!(batches.len(), 1);
    assert_eq!((batches[0].id, batches[0].records), (second, 1));
}

#[test]
fn a_record_larger_than_a_batch_leaves_alone_and_in_order() {
    let mut batcher = Batcher::new();
    batcher.push(source(1), b"before", START);
    batcher.push(source(1), &[7; 256 * 1024 + 1], START);

    let batches = drain(&mut batcher, START);
    assert_eq!(batches.len(), 2);
    assert_eq!(batches[0].bytes, b"before");
    assert_eq!(batches[1].bytes, [7; 256 * 1024 + 1]);
    assert_eq!(batches[1].records, 1);
}

#[test]
fn a_batch_closes_100_ms_after_its_first_record() {
    let [first, _, other_block] = hosts();
    let millis = Duration::from_millis;
    let mut batcher = Batcher::new();
    assert_eq!(batcher.next_deadline(), None);
    let old = batcher.push(first, b"1", START);
    let young = batcher.push(other_block, b"2", START + millis(50));
    batcher.push(first, b"3", START + millis(99));
    assert_eq!(batcher.next_deadline(), Some(START + millis(100)));
    assert!(batcher.next_sealed(START + millis(99)).is_none());

    let batches = drain(&mut batcher, START + millis(100));
    assert_eq!(batches.len(), 1);
    assert_eq!((batches[0].id, batches[0].records), (old, 2));
    assert_eq!(batcher.next_deadline(), Some(START + millis(150)));

    // A record that comes after the deadline does not join the old batch.
    assert_ne!(batcher.push(other_block, b"4", START + millis(150)), young);
    let batches = drain(&mut batcher, START + millis(150));
    assert_eq!(batches.len(), 1);
    assert_eq!((batches[0].id, batches[0].records), (young, 1));
}

/// A buffer that comes back brings none of its old records along.
#[test]
fn a_recycled_buffer_starts_empty() {
    let mut batcher = Batcher::new();
    batcher.push(source(1), b"old", START);
    batcher.seal_all();
    let batch = batcher.next_sealed(START).unwrap();
    batcher.recycle(batch);

    batcher.push(source(2), b"new", START);
    batcher.seal_all();
    let batch = batcher.next_sealed(START).unwrap();
    assert_eq!((batch.records, &batch.bytes[..]), (1, &b"new"[..]));
}
