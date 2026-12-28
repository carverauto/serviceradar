use super::*;
use criterion::{Criterion, Throughput};
use hegel::{TestCase, generators as gs};
use std::hint::black_box;
use std::time::Duration;

fn batch(block: Block, records: usize, payload: Vec<u8>) -> SpooledBatch {
    SpooledBatch {
        block,
        subject: snmp_trap::trap_subject("site.example", block),
        msg_id: crate::msg_id::next_msg_id(),
        records,
        payload: Bytes::from(payload),
    }
}

#[hegel::test]
fn replay_preserves_identity_and_borrows_payload(tc: TestCase) {
    let index = tc.draw(gs::integers::<u8>());
    let records = tc.draw(gs::integers::<u16>()) as usize;
    let payload = tc.draw(gs::binary().min_size(1).max_size(4096));
    let block = Block::from_index(index % (Block::COUNT as u8)).unwrap();
    let original = batch(block, records, payload);
    let bytes = Bytes::from(encode_batch(&original).unwrap());
    if usize::from(index) >= Block::COUNT {
        assert!(decode_batch(index, bytes.clone()).is_err());
    }
    let restored = decode_batch(block.as_u8(), bytes.clone()).unwrap();
    assert_eq!(restored.block, block);
    assert_eq!(restored.msg_id, original.msg_id);
    assert_eq!(restored.subject, original.subject);
    assert_eq!(restored.records, records);
    assert_eq!(restored.payload, original.payload);
    let start = bytes.len() - original.payload.len();
    assert_eq!(restored.payload.as_ptr(), bytes[start..].as_ptr());
    let truncated = tc.draw(gs::integers::<usize>().max_value(start - 1));
    assert!(decode_batch(block.as_u8(), bytes.slice(..truncated)).is_err());
}

#[test]
#[ignore = "run with //rust/trapd:trapd_bench"]
fn bench_trap_spool() {
    let mut criterion = Criterion::default()
        .warm_up_time(Duration::from_millis(500))
        .measurement_time(Duration::from_secs(1))
        .sample_size(20);
    if let Ok(tmp) = std::env::var("TEST_TMPDIR") {
        criterion = criterion.output_directory(&Path::new(&tmp).join("criterion"));
    }
    let mut group = criterion.benchmark_group("trap_spool");
    for size in [1024, 64 * 1024] {
        let batch = batch(Block::from_index(17).unwrap(), 32, vec![42; size]);
        let bytes = Bytes::from(encode_batch(&batch).unwrap());
        group.throughput(Throughput::Bytes(size as u64));
        group.bench_function(format!("encode_{size}"), |b| {
            b.iter(|| encode_batch(black_box(&batch)).unwrap())
        });
        group.bench_function(format!("replay_{size}"), |b| {
            b.iter(|| {
                decode_batch(black_box(batch.block.as_u8()), black_box(bytes.clone())).unwrap()
            })
        });
    }
    group.finish();
}
