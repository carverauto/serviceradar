//! Bounded per-block disk spool for trap batches awaiting JetStream ack.
//!
//! Layout:
//! `<state_dir>/spool/b<000..127>/<seq:020>.batch`
//!
//! Each file stores a tiny binary header followed by the exact published bytes
//! (so retries reuse identical payload bytes and `Nats-Msg-Id`). Writes are
//! atomic (`tmp` -> `sync_all` -> rename -> fsync directory) so a crash never
//! produces a partial batch. Inform response bytes are never spooled.

use anyhow::{Context, Result};
use prost::bytes::Bytes;
use snmp_trap::Block;
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

const HEADER_MAGIC: &[u8; 4] = b"SRSP";
const HEADER_VERSION: u8 = 1;
const OTLP_ZSTD: u8 = 1;
/// magic(4) + ver(1) + codec(1) + msg_id_len(2) + subject_len(2) + records(4)
const HEADER_FIXED_BYTES: usize = 14;

/// A batch persisted on disk awaiting replay.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpooledBatch {
    pub block: Block,
    pub subject: String,
    pub msg_id: String,
    pub records: usize,
    pub payload: Bytes,
}

const INITIAL_TAIL_SEQ: u64 = 1u64 << 32;

struct BlockQueue {
    dir: PathBuf,
    /// Ordered oldest-first: sequence -> (filename, file_size_bytes)
    files: BTreeMap<u64, (PathBuf, u64)>,
    next_seq: u64,
}

enum ReadBatchError {
    Io(anyhow::Error),
    Invalid(anyhow::Error),
}

/// Bounded FIFO disk spool partitioned by [`Block`].
pub struct DiskSpool {
    root: PathBuf,
    max_bytes: u64,
    total_bytes: u64,
    total_batches: u64,
    blocks: BTreeMap<u8, BlockQueue>,
}

impl DiskSpool {
    /// Opens or creates the spool under `<state_dir>/spool`, recovering any
    /// previously persisted batches in FIFO order.
    pub fn open(state_dir: &Path, max_bytes: u64) -> Result<Self> {
        let root = state_dir.join("spool");
        fs::create_dir_all(&root)
            .with_context(|| format!("failed to create spool directory {}", root.display()))?;

        let mut spool = Self {
            root,
            max_bytes,
            total_bytes: 0,
            total_batches: 0,
            blocks: BTreeMap::new(),
        };
        spool.recover()?;
        Ok(spool)
    }

    fn recover(&mut self) -> Result<()> {
        let mut quarantined = 0u64;
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let Some(idx_str) = name.strip_prefix('b') else {
                continue;
            };
            let Ok(idx) = idx_str.parse::<u8>() else {
                continue;
            };
            if usize::from(idx) >= Block::COUNT {
                continue;
            }

            let mut files = BTreeMap::new();
            let mut max_seq = INITIAL_TAIL_SEQ;
            for file_entry in fs::read_dir(&path)? {
                let file_entry = file_entry?;
                let fpath = file_entry.path();
                let Some(fname) = fpath.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if fname.ends_with(".tmp") {
                    let _ = fs::remove_file(&fpath);
                    continue;
                }
                let Some(seq_str) = fname.strip_suffix(".batch") else {
                    continue;
                };
                let Ok(seq) = seq_str.parse::<u64>() else {
                    continue;
                };
                max_seq = max_seq.max(seq + 1);
                match read_batch_file(idx, &fpath) {
                    Ok(_) => {
                        let size = file_entry.metadata()?.len();
                        self.total_bytes = self.total_bytes.saturating_add(size);
                        self.total_batches = self.total_batches.saturating_add(1);
                        files.insert(seq, (fpath, size));
                    }
                    Err(ReadBatchError::Invalid(err)) => {
                        let dest = quarantine_file(&self.root, idx, &fpath)?;
                        quarantined += 1;
                        log::warn!(
                            "quarantined incompatible trap spool batch {} to {}: {err:#}",
                            fpath.display(),
                            dest.display()
                        );
                    }
                    Err(ReadBatchError::Io(err)) => return Err(err),
                }
            }

            if !files.is_empty() {
                self.blocks.insert(
                    idx,
                    BlockQueue {
                        dir: path,
                        files,
                        next_seq: max_seq,
                    },
                );
            }
        }
        if quarantined > 0 {
            log::warn!(
                "quarantined {quarantined} incompatible trap spool batch(es) under {}; \
                 drain pending trap spools before upgrading to OTLP-only releases",
                self.root.join("quarantine").display()
            );
        }
        Ok(())
    }

    pub fn total_bytes(&self) -> u64 {
        self.total_bytes
    }

    pub fn total_batches(&self) -> u64 {
        self.total_batches
    }

    pub fn has_block(&self, block_idx: u8) -> bool {
        self.blocks
            .get(&block_idx)
            .is_some_and(|q| !q.files.is_empty())
    }

    pub fn blocks_with_spooled(&self) -> Vec<u8> {
        self.blocks
            .iter()
            .filter(|(_, q)| !q.files.is_empty())
            .map(|(&idx, _)| idx)
            .collect()
    }

    /// Persists a batch durably at the tail of its block queue.
    pub fn enqueue(&mut self, block_idx: u8, batch: &SpooledBatch) -> Result<()> {
        self.enqueue_at(block_idx, batch, false)
    }

    /// Persists a failed live batch at the head of its block queue so it replays
    /// ahead of newer batches that spooled while it was in flight.
    pub fn enqueue_front(&mut self, block_idx: u8, batch: &SpooledBatch) -> Result<()> {
        self.enqueue_at(block_idx, batch, true)
    }

    fn enqueue_at(&mut self, block_idx: u8, batch: &SpooledBatch, front: bool) -> Result<()> {
        let encoded = encode_batch(batch)?;
        let size = encoded.len() as u64;
        if self.total_bytes.saturating_add(size) > self.max_bytes {
            anyhow::bail!(
                "spool full: {} + {} > {} bytes",
                self.total_bytes,
                size,
                self.max_bytes
            );
        }

        let dir = self.root.join(format!("b{block_idx:03}"));
        let queue = self.blocks.entry(block_idx).or_insert_with(|| BlockQueue {
            dir: dir.clone(),
            files: BTreeMap::new(),
            next_seq: INITIAL_TAIL_SEQ,
        });
        fs::create_dir_all(&queue.dir)?;

        let seq = if front {
            queue
                .files
                .keys()
                .next()
                .copied()
                .unwrap_or(INITIAL_TAIL_SEQ)
                .checked_sub(1)
                .ok_or_else(|| anyhow::anyhow!("spool head sequence exhausted"))?
        } else {
            queue.next_seq
        };
        let final_path = queue.dir.join(format!("{seq:020}.batch"));
        let tmp_path = queue.dir.join(format!("{seq:020}.batch.tmp"));

        {
            let mut file = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&tmp_path)
                .with_context(|| {
                    format!("failed to open spool temp file {}", tmp_path.display())
                })?;
            file.write_all(&encoded)?;
            file.sync_all()?;
        }
        fs::rename(&tmp_path, &final_path)?;
        sync_dir(&queue.dir);

        if !front {
            queue.next_seq = seq + 1;
        }
        queue.files.insert(seq, (final_path, size));
        self.total_bytes = self.total_bytes.saturating_add(size);
        self.total_batches = self.total_batches.saturating_add(1);
        Ok(())
    }

    /// Reads the oldest batch for `block_idx` without removing it.
    #[cfg(test)]
    pub fn peek_oldest(&self, block_idx: u8) -> Result<Option<(u64, SpooledBatch)>> {
        let Some(queue) = self.blocks.get(&block_idx) else {
            return Ok(None);
        };
        let Some((&seq, (path, _))) = queue.files.iter().next() else {
            return Ok(None);
        };
        match read_batch_file(block_idx, path) {
            Ok(batch) => Ok(Some((seq, batch))),
            Err(ReadBatchError::Io(err) | ReadBatchError::Invalid(err)) => Err(err),
        }
    }

    /// Reads the oldest valid batch for `block_idx`, moving any incompatible or
    /// corrupt head batch into `<spool>/quarantine/` so it cannot block replay.
    pub fn peek_replayable(&mut self, block_idx: u8) -> Result<Option<(u64, SpooledBatch)>> {
        loop {
            let Some((seq, path)) = self
                .blocks
                .get(&block_idx)
                .and_then(|queue| queue.files.iter().next())
                .map(|(&seq, (path, _))| (seq, path.clone()))
            else {
                return Ok(None);
            };
            match read_batch_file(block_idx, &path) {
                Ok(batch) => return Ok(Some((seq, batch))),
                Err(ReadBatchError::Invalid(err)) => {
                    let dest = quarantine_file(&self.root, block_idx, &path)?;
                    if let Some(queue) = self.blocks.get_mut(&block_idx) {
                        if let Some((_, size)) = queue.files.remove(&seq) {
                            self.total_bytes = self.total_bytes.saturating_sub(size);
                            self.total_batches = self.total_batches.saturating_sub(1);
                        }
                        if queue.files.is_empty() {
                            self.blocks.remove(&block_idx);
                        }
                    }
                    log::warn!(
                        "quarantined incompatible trap spool batch {} to {}: {err:#}",
                        path.display(),
                        dest.display()
                    );
                }
                Err(ReadBatchError::Io(err)) => return Err(err),
            }
        }
    }

    /// Deletes the specified oldest batch after durable broker acknowledgement.
    pub fn remove(&mut self, block_idx: u8, seq: u64) -> Result<()> {
        let Some(queue) = self.blocks.get_mut(&block_idx) else {
            return Ok(());
        };
        let Some((path, size)) = queue.files.remove(&seq) else {
            return Ok(());
        };
        if path.exists() {
            fs::remove_file(&path)
                .with_context(|| format!("failed to remove spooled batch {}", path.display()))?;
            sync_dir(&queue.dir);
        }
        self.total_bytes = self.total_bytes.saturating_sub(size);
        self.total_batches = self.total_batches.saturating_sub(1);
        if queue.files.is_empty() {
            self.blocks.remove(&block_idx);
        }
        Ok(())
    }
}

fn encode_batch(batch: &SpooledBatch) -> Result<Vec<u8>> {
    let msg_id_bytes = batch.msg_id.as_bytes();
    let subject_bytes = batch.subject.as_bytes();
    let msg_id_len = u16::try_from(msg_id_bytes.len()).context("msg_id exceeds u16")?;
    let subject_len = u16::try_from(subject_bytes.len()).context("subject exceeds u16")?;
    let records = u32::try_from(batch.records).unwrap_or(u32::MAX);

    let mut out = Vec::with_capacity(
        HEADER_FIXED_BYTES + msg_id_bytes.len() + subject_bytes.len() + batch.payload.len(),
    );
    out.extend_from_slice(HEADER_MAGIC);
    out.push(HEADER_VERSION);
    out.push(OTLP_ZSTD);
    out.extend_from_slice(&msg_id_len.to_le_bytes());
    out.extend_from_slice(&subject_len.to_le_bytes());
    out.extend_from_slice(&records.to_le_bytes());
    out.extend_from_slice(msg_id_bytes);
    out.extend_from_slice(subject_bytes);
    out.extend_from_slice(&batch.payload);
    Ok(out)
}

fn decode_batch(block_idx: u8, data: Bytes) -> Result<SpooledBatch> {
    if data.len() < HEADER_FIXED_BYTES {
        anyhow::bail!("spooled batch truncated (header)");
    }
    if &data[0..4] != HEADER_MAGIC {
        anyhow::bail!("spooled batch has invalid magic");
    }
    if data[4] != HEADER_VERSION {
        anyhow::bail!("unsupported spool format version {}", data[4]);
    }
    anyhow::ensure!(data[5] == OTLP_ZSTD, "unsupported trap spool codec");
    let msg_id_len = u16::from_le_bytes([data[6], data[7]]) as usize;
    let subject_len = u16::from_le_bytes([data[8], data[9]]) as usize;
    let records = u32::from_le_bytes([data[10], data[11], data[12], data[13]]) as usize;

    let mut pos = HEADER_FIXED_BYTES;
    if data.len() < pos + msg_id_len + subject_len {
        anyhow::bail!("spooled batch truncated (metadata)");
    }
    let msg_id = std::str::from_utf8(&data[pos..pos + msg_id_len])?.to_string();
    pos += msg_id_len;
    let subject = std::str::from_utf8(&data[pos..pos + subject_len])?.to_string();
    pos += subject_len;
    let payload = data.slice(pos..);

    let block = Block::from_index(block_idx).context("invalid spool block index")?;
    Ok(SpooledBatch {
        block,
        subject,
        msg_id,
        records,
        payload,
    })
}

fn read_batch_file(block_idx: u8, path: &Path) -> std::result::Result<SpooledBatch, ReadBatchError> {
    let mut buf = Vec::new();
    let mut file = File::open(path)
        .with_context(|| format!("failed to open spooled batch {}", path.display()))
        .map_err(ReadBatchError::Io)?;
    file.read_to_end(&mut buf)
        .with_context(|| format!("failed to read spooled batch {}", path.display()))
        .map_err(ReadBatchError::Io)?;
    decode_batch(block_idx, buf.into()).map_err(ReadBatchError::Invalid)
}

fn quarantine_file(root: &Path, block_idx: u8, src: &Path) -> Result<PathBuf> {
    let dest_dir = root.join("quarantine").join(format!("b{block_idx:03}"));
    fs::create_dir_all(&dest_dir)
        .with_context(|| format!("failed to create quarantine dir {}", dest_dir.display()))?;
    let fname = src
        .file_name()
        .ok_or_else(|| anyhow::anyhow!("spool batch has no filename: {}", src.display()))?;
    let mut dest = dest_dir.join(fname);
    if dest.exists() {
        let stem = fname.to_string_lossy();
        let mut suffix = 1u64;
        loop {
            let candidate = dest_dir.join(format!("{stem}.{suffix}"));
            if !candidate.exists() {
                dest = candidate;
                break;
            }
            suffix += 1;
        }
    }
    fs::rename(src, &dest).with_context(|| {
        format!(
            "failed to quarantine spooled batch {} to {}",
            src.display(),
            dest.display()
        )
    })?;
    if let Some(src_dir) = src.parent() {
        sync_dir(src_dir);
    }
    sync_dir(&dest_dir);
    Ok(dest)
}

fn sync_dir(dir: &Path) {
    if let Ok(file) = File::open(dir) {
        let _ = file.sync_all();
    }
}

#[cfg(test)]
mod properties;

#[cfg(test)]
mod tests {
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
    fn recover_quarantines_legacy_codec_and_keeps_valid_otlp_batches() {
        let dir = tempfile::tempdir().unwrap();
        let block = Block::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 30)));
        let idx = block.as_u8();
        let block_dir = dir.path().join("spool").join(format!("b{idx:03}"));
        fs::create_dir_all(&block_dir).unwrap();

        let legacy = sample_batch(block, "legacy-json", b"{\"trap\":1}");
        let mut legacy_raw = encode_batch(&legacy).unwrap();
        legacy_raw[5] = 0;
        let legacy_path = block_dir.join(format!("{:020}.batch", INITIAL_TAIL_SEQ));
        fs::write(&legacy_path, &legacy_raw).unwrap();

        let valid = sample_batch(block, "otlp-1", b"zstd-payload");
        let valid_raw = encode_batch(&valid).unwrap();
        let valid_path = block_dir.join(format!("{:020}.batch", INITIAL_TAIL_SEQ + 1));
        fs::write(&valid_path, &valid_raw).unwrap();

        let mut reopened = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
        assert_eq!(reopened.total_batches(), 1);
        assert_eq!(reopened.total_bytes(), valid_raw.len() as u64);
        assert!(!legacy_path.exists());
        let quarantined = dir
            .path()
            .join("spool")
            .join("quarantine")
            .join(format!("b{idx:03}"))
            .join(format!("{:020}.batch", INITIAL_TAIL_SEQ));
        assert_eq!(fs::read(&quarantined).unwrap(), legacy_raw);

        let (seq, batch) = reopened.peek_replayable(idx).unwrap().unwrap();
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
}
