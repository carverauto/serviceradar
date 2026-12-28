//! Decides when an inform is stored and when it is answered.

use crate::batcher::BatchId;
use crate::decoder::Inform;
use std::collections::{HashMap, VecDeque};
use std::hash::BuildHasher;
use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

/// The response to an inform.
///
/// The bytes repeat the community and the varbinds of the request. They are only
/// for sending to the address, never for a log or a store, so this type has no
/// `Debug` form.
pub struct Answer {
    pub to: SocketAddr,
    pub bytes: Vec<u8>,
}

/// What an arriving inform is.
pub enum Arrival {
    /// Add the record to a batch and call [`InformTracker::wait_for`] with
    /// its ID before reporting the storage outcome.
    New,
    /// A retransmission of an inform whose batch is not stored yet. Drop it: the
    /// inform is answered when the batch is stored.
    Waiting,
    /// A retransmission of a stored inform. Send the answer and drop it.
    Stored(Answer),
}

/// Remembers informs, so that each is stored once and answered only after it is
/// stored.
///
/// An inform is recognised by the sender's address and port, the request ID and a
/// hash of the message. The hash is there because a device that restarts can use
/// the same request IDs for other informs. An inform that changes in any byte when
/// it is sent again is stored again.
///
/// **What it holds.** While an inform waits for its batch, the tracker holds the
/// finished response, because the datagram is gone when the batch is stored. It
/// drops those bytes as soon as the batch is stored or lost. After that it
/// remembers only what it recognises the inform by, for [`Self::MEMORY`]; a
/// retransmission brings the bytes for its own answer.
///
/// **When it is full.** It forgets the inform that was stored longest ago. If
/// every inform it knows is still waiting, or the held responses reach
/// [`Self::MAX_HELD_BYTES`], a new inform is not remembered: its trap is stored
/// like any other, but it is never answered, and a retransmission is stored
/// again. A repeated trap is better than a lost one.
///
/// It serves the batches of one [`Batcher`](crate::Batcher), because it knows a
/// batch by its [`BatchId`]. The caller reports every batch that informs wait for
/// with [`Self::batch_stored`] or [`Self::batch_lost`].
#[derive(Default)]
pub struct InformTracker {
    known: HashMap<Key, State>,
    waiting: HashMap<BatchId, Vec<Waiting>>,
    held_bytes: usize,
    /// The stored informs and when they were stored, oldest first.
    stored: VecDeque<(Duration, Key)>,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct Key {
    address: IpAddr,
    port: u16,
    request_id: i64,
    /// Hashed with the random keys of `InformTracker::known`, so a sender cannot
    /// choose two messages with the same hash.
    message_hash: u64,
}

#[derive(Clone, Copy)]
enum State {
    Waiting,
    Stored,
}

struct Waiting {
    arrived: Duration,
    key: Key,
    answer: Answer,
}

impl InformTracker {
    /// How long a stored inform is remembered. It covers a sender that tries four
    /// times at intervals of 30 seconds.
    pub const MEMORY: Duration = Duration::from_secs(120);
    pub const MAX_INFORMS: usize = 65_536;
    pub const MAX_HELD_BYTES: usize = 16 * 1024 * 1024;

    pub fn new() -> Self {
        Self::default()
    }

    /// Looks up an inform that has just arrived.
    pub fn arrival(&mut self, source: SocketAddr, inform: &Inform<'_>, now: Duration) -> Arrival {
        while let Some(&(since, _)) = self.stored.front()
            && since + Self::MEMORY <= now
        {
            self.forget_oldest_stored();
        }
        match self.known.get(&self.key(source, inform)) {
            None => Arrival::New,
            Some(State::Waiting) => Arrival::Waiting,
            Some(State::Stored) => Arrival::Stored(Answer::new(source, inform)),
        }
    }

    /// Holds the answer to a new inform until this batch, which holds its record,
    /// is stored. Returns whether the inform will be answered; it is not when the
    /// tracker is full.
    pub fn wait_for(
        &mut self,
        batch: BatchId,
        source: SocketAddr,
        inform: &Inform<'_>,
        arrived: Duration,
    ) -> bool {
        let answer = Answer::new(source, inform);
        if self.held_bytes + answer.bytes.len() > Self::MAX_HELD_BYTES {
            return false;
        }
        if self.known.len() >= Self::MAX_INFORMS && !self.forget_oldest_stored() {
            return false;
        }
        let key = self.key(source, inform);
        self.held_bytes += answer.bytes.len();
        self.known.insert(key, State::Waiting);
        self.waiting.entry(batch).or_default().push(Waiting {
            arrived,
            key,
            answer,
        });
        true
    }

    /// The first inform in a batch sets the deadline for storage. Duplicate
    /// arrivals and subsequent informs must not restart its timer.
    pub fn first_waiting_at(&self, batch: BatchId) -> Option<Duration> {
        Some(self.waiting.get(&batch)?.first()?.arrived)
    }

    /// The batch is durable: stored by the hub or synced to a persistent spool.
    /// Returns the answers to send.
    pub fn batch_stored(&mut self, batch: BatchId, now: Duration) -> Vec<Answer> {
        let waiting = self.take_waiting(batch);
        for inform in &waiting {
            self.known.insert(inform.key, State::Stored);
            self.stored.push_back((now, inform.key));
        }
        waiting.into_iter().map(|inform| inform.answer).collect()
    }

    /// The batch could not be stored. Its informs are forgotten without an answer,
    /// so a retransmission is stored as a new inform.
    pub fn batch_lost(&mut self, batch: BatchId) {
        for inform in self.take_waiting(batch) {
            self.known.remove(&inform.key);
        }
    }

    fn key(&self, source: SocketAddr, inform: &Inform<'_>) -> Key {
        Key {
            address: source.ip(),
            port: source.port(),
            request_id: inform.request_id,
            message_hash: self.known.hasher().hash_one(inform.message),
        }
    }

    fn take_waiting(&mut self, batch: BatchId) -> Vec<Waiting> {
        let waiting = self.waiting.remove(&batch).unwrap_or_default();
        for inform in &waiting {
            self.held_bytes -= inform.answer.bytes.len();
        }
        waiting
    }

    /// Returns whether there was one to forget.
    fn forget_oldest_stored(&mut self) -> bool {
        self.stored
            .pop_front()
            .is_some_and(|(_, key)| self.known.remove(&key).is_some())
    }
}

impl Answer {
    fn new(to: SocketAddr, inform: &Inform<'_>) -> Self {
        Self {
            to,
            bytes: inform.response(),
        }
    }
}
