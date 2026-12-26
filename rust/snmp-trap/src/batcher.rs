//! Collects encoded records into batches, one open batch for each block.

use crate::block::Block;
use std::collections::VecDeque;
use std::net::IpAddr;
use std::time::Duration;

/// Names a batch within one [`Batcher`]. It is not a message ID: a restart
/// begins again at the same number.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct BatchId(u64);

/// Records of one block, in arrival order.
pub struct Batch {
    pub id: BatchId,
    pub block: Block,
    /// How many records [`Self::bytes`] holds.
    pub records: usize,
    /// The encoded records, one directly after the other. The record encoding
    /// has to say where each ends, as a repeated protobuf field does.
    pub bytes: Vec<u8>,
}

struct Open {
    batch: Batch,
    since: Duration,
}

/// Batches the records of one partition. A worker that serves several partitions
/// has a batcher for each.
///
/// A batch closes at [`Self::MAX_RECORDS`], [`Self::MAX_BYTES`] or
/// [`Self::MAX_AGE`]. Closed batches wait inside until [`Self::next_sealed`]
/// takes them, so the caller drains it after every turn.
pub struct Batcher {
    open: [Option<Open>; Block::COUNT],
    sealed: VecDeque<Batch>,
    /// Empty buffers of [`Self::MAX_BYTES`], at most one for each block.
    spare: Vec<Vec<u8>>,
    next_id: u64,
}

impl Batcher {
    pub const MAX_RECORDS: usize = 256;
    pub const MAX_BYTES: usize = 256 * 1024;
    pub const MAX_AGE: Duration = Duration::from_millis(100);

    pub fn new() -> Self {
        Self {
            open: [const { None }; Block::COUNT],
            sealed: VecDeque::new(),
            spare: Vec::new(),
            next_id: 0,
        }
    }

    /// Adds a record from this source and returns the batch that holds it. A
    /// record larger than [`Self::MAX_BYTES`] gets a batch of its own.
    pub fn push(&mut self, source: IpAddr, record: &[u8], now: Duration) -> BatchId {
        let block = Block::of(source);
        if self.open[block.index()].as_ref().is_some_and(|open| {
            open.is_due(now) || open.batch.bytes.len() + record.len() > Self::MAX_BYTES
        }) {
            self.seal(block.index());
        }

        let open = self.open[block.index()].get_or_insert_with(|| {
            let id = BatchId(self.next_id);
            self.next_id += 1;
            Open {
                batch: Batch {
                    id,
                    block,
                    records: 0,
                    bytes: self
                        .spare
                        .pop()
                        .unwrap_or_else(|| Vec::with_capacity(Self::MAX_BYTES)),
                },
                since: now,
            }
        });
        open.batch.bytes.extend_from_slice(record);
        open.batch.records += 1;

        let Batch { id, records, .. } = open.batch;
        if records == Self::MAX_RECORDS || open.batch.bytes.len() >= Self::MAX_BYTES {
            self.seal(block.index());
        }
        id
    }

    /// Takes the next closed batch, closing those that reached
    /// [`Self::MAX_AGE`]. Batches of one block come in order.
    pub fn next_sealed(&mut self, now: Duration) -> Option<Batch> {
        if self.sealed.is_empty() {
            let due = self
                .open
                .iter()
                .position(|open| open.as_ref().is_some_and(|open| open.is_due(now)))?;
            self.seal(due);
        }
        self.sealed.pop_front()
    }

    /// When the oldest open batch reaches [`Self::MAX_AGE`].
    pub fn next_deadline(&self) -> Option<Duration> {
        self.open.iter().flatten().map(Open::deadline).min()
    }

    /// Closes every open batch, for a shutdown.
    pub fn seal_all(&mut self) {
        for index in 0..Block::COUNT {
            self.seal(index);
        }
    }

    /// Takes back a batch whose bytes are no longer needed, to use its buffer
    /// again.
    pub fn recycle(&mut self, batch: Batch) {
        if self.spare.len() < Block::COUNT {
            let mut bytes = batch.bytes;
            bytes.clear();
            bytes.shrink_to(Self::MAX_BYTES);
            self.spare.push(bytes);
        }
    }

    fn seal(&mut self, index: usize) {
        self.sealed
            .extend(self.open[index].take().map(|open| open.batch));
    }
}

impl Default for Batcher {
    fn default() -> Self {
        Self::new()
    }
}

impl Open {
    fn deadline(&self) -> Duration {
        self.since + Batcher::MAX_AGE
    }

    fn is_due(&self, now: Duration) -> bool {
        self.deadline() <= now
    }
}
