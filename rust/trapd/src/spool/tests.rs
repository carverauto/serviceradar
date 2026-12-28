use super::*;
use std::net::{IpAddr, Ipv4Addr};

fn sample_batch(block: Block, msg_id: &str, payload: &[u8]) -> SpooledBatch {
    SpooledBatch {
        block,
        subject: snmp_trap::trap_subject("site01", block),
        msg_id: msg_id.to_string(),
        records: 3,
        payload: Bytes::copy_from_slice(payload),
    }
}

#[test]
fn replay_rejects_an_unknown_codec_and_shares_the_read_buffer() {
    let original = sample_batch(Block::from_index(3).unwrap(), "batch-1", b"compressed");
    let mut raw = encode_batch(&original).unwrap();
    raw[5] = 0;
    assert!(decode_batch(3, Bytes::copy_from_slice(&raw)).is_err());
    raw[5] = OTLP_ZSTD;
    let bytes = Bytes::from(raw);
    let batch = decode_batch(3, bytes.clone()).unwrap();
    assert_eq!(batch, original);
    assert_eq!(
        batch.payload.as_ptr(),
        bytes[bytes.len() - batch.payload.len()..].as_ptr()
    );
}

#[test]
fn spool_persists_fifo_and_recovers_after_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let block = Block::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 10)));
    let idx = block.as_u8();

    {
        let mut spool = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
        spool
            .enqueue(idx, &sample_batch(block, "m1", b"first"))
            .unwrap();
        spool
            .enqueue(idx, &sample_batch(block, "m2", b"second"))
            .unwrap();
        assert_eq!(spool.total_batches(), 2);
        assert!(spool.has_block(idx));
    }

    let mut reopened = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    assert_eq!(reopened.total_batches(), 2);

    let (seq1, b1) = reopened.peek_oldest(idx).unwrap().unwrap();
    assert_eq!(b1.msg_id, "m1");
    assert_eq!(b1.payload.as_ref(), b"first");
    reopened.remove(idx, seq1).unwrap();

    let (seq2, b2) = reopened.peek_oldest(idx).unwrap().unwrap();
    assert_eq!(b2.msg_id, "m2");
    assert_eq!(b2.payload.as_ref(), b"second");
    reopened.remove(idx, seq2).unwrap();

    assert_eq!(reopened.total_batches(), 0);
    assert_eq!(reopened.total_bytes(), 0);
    assert!(!reopened.has_block(idx));
}

#[test]
fn recover_quarantines_unknown_codec_and_keeps_valid_otlp_batches() {
    let dir = tempfile::tempdir().unwrap();
    let block = Block::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 30)));
    let idx = block.as_u8();
    let block_dir = dir.path().join("spool").join(format!("b{idx:03}"));
    fs::create_dir_all(&block_dir).unwrap();

    let unsupported = sample_batch(block, "unsupported-codec", b"unreadable");
    let mut unsupported_raw = encode_batch(&unsupported).unwrap();
    unsupported_raw[5] = 0;
    let unsupported_path = block_dir.join(format!("{:020}.batch", INITIAL_TAIL_SEQ));
    fs::write(&unsupported_path, &unsupported_raw).unwrap();

    let valid = sample_batch(block, "otlp-1", b"zstd-payload");
    let valid_raw = encode_batch(&valid).unwrap();
    let valid_path = block_dir.join(format!("{:020}.batch", INITIAL_TAIL_SEQ + 1));
    fs::write(&valid_path, &valid_raw).unwrap();

    let mut reopened = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    assert_eq!(reopened.total_batches(), 1);
    assert_eq!(reopened.total_bytes(), valid_raw.len() as u64);
    assert!(!unsupported_path.exists());
    let quarantined = dir
        .path()
        .join("spool")
        .join("quarantine")
        .join(format!("b{idx:03}"))
        .join(format!("{:020}.batch", INITIAL_TAIL_SEQ));
    assert_eq!(fs::read(&quarantined).unwrap(), unsupported_raw);

    let (seq, batch) = reopened.peek_replayable(idx, |_| {}).unwrap().unwrap();
    assert_eq!(batch, valid);
    reopened.remove(idx, seq).unwrap();
    assert_eq!(reopened.total_batches(), 0);
    assert!(!reopened.has_block(idx));
}

#[test]
fn spool_rejects_when_max_bytes_exceeded() {
    let dir = tempfile::tempdir().unwrap();
    let block = Block::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 20)));
    let idx = block.as_u8();
    let mut spool = DiskSpool::open(dir.path(), 64).unwrap();
    let err = spool
        .enqueue(idx, &sample_batch(block, "big", &[0u8; 128]))
        .expect_err("expected spool full error");
    assert!(err.to_string().contains("spool full"));
    assert_eq!(spool.total_batches(), 0);
}
