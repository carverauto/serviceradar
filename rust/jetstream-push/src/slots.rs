// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Fixed-capacity, zero-allocation correlation slot table for in-flight publishes.

use std::{
    sync::atomic::{AtomicU64, Ordering},
    task::Waker,
};

use crate::client::{ConfirmedAck, PublishError, PublishTicket};

static NEXT_TABLE_ID: AtomicU64 = AtomicU64::new(1);

fn next_table_id() -> u64 {
    loop {
        let id = NEXT_TABLE_ID.fetch_add(1, Ordering::Relaxed);
        if id != 0 {
            return id;
        }
    }
}

/// Maximum inline byte length for `expected_stream` and `expected_domain`.
pub const MAX_META_LEN: usize = 128;

/// Tracks pending and completed JetStream publish acks without heap allocation.
pub struct SlotTable {
    id: u64,
    slots: Box<[Slot]>,
    max_in_flight: usize,
    mask: usize,
    in_flight: usize,
    waker_count: usize,
    generation: u64,
    next_token: u64,
}

struct Slot {
    token: u64,
    generation: u64,
    stream: [u8; MAX_META_LEN],
    stream_len: u8,
    domain: [u8; MAX_META_LEN],
    domain_len: u8,
    has_domain: bool,
    waker: Option<Waker>,
    state: SlotState,
}

impl Slot {
    fn empty() -> Self {
        Self {
            token: 0,
            generation: 0,
            stream: [0u8; MAX_META_LEN],
            stream_len: 0,
            domain: [0u8; MAX_META_LEN],
            domain_len: 0,
            has_domain: false,
            waker: None,
            state: SlotState::Empty,
        }
    }

    fn clear(&mut self) {
        self.token = 0;
        self.generation = 0;
        self.stream_len = 0;
        self.domain_len = 0;
        self.has_domain = false;
        self.waker = None;
        self.state = SlotState::Empty;
    }

    fn matches(&self, token: u64, generation: u64) -> bool {
        self.token == token && self.generation == generation
    }
}

enum SlotState {
    Empty,
    Pending,
    Done(Result<ConfirmedAck, PublishError>),
}

impl SlotTable {
    /// Allocates a fixed slot table enforcing `requested_capacity.max(1)` in-flight.
    pub fn new(requested_capacity: usize) -> Self {
        let max_in_flight = requested_capacity.max(1);
        let cap = max_in_flight.next_power_of_two();
        let slots = (0..cap)
            .map(|_| Slot::empty())
            .collect::<Vec<_>>()
            .into_boxed_slice();
        Self {
            id: next_table_id(),
            slots,
            max_in_flight,
            mask: cap - 1,
            in_flight: 0,
            waker_count: 0,
            generation: 1,
            next_token: 1,
        }
    }

    #[inline]
    pub fn owns(&self, ticket: PublishTicket) -> bool {
        ticket.publisher_id == self.id
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.max_in_flight
    }

    #[inline]
    pub fn in_flight(&self) -> usize {
        self.in_flight
    }

    /// Returns `true` when `allocate` can immediately reserve the next slot without colliding.
    #[inline]
    pub fn can_allocate(&self) -> bool {
        self.in_flight < self.max_in_flight
            && matches!(
                self.slots[(self.next_token as usize) & self.mask].state,
                SlotState::Empty
            )
    }

    #[inline]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Advances the connection generation (wrapping away from 0).
    pub fn advance_generation(&mut self) -> u64 {
        self.generation = self.generation.wrapping_add(1).max(1);
        self.generation
    }

    /// Reserves a slot for an outbound publish. Fails closed with `QueueFull`
    /// if the table is full or the indexed slot is still occupied.
    pub fn allocate(
        &mut self,
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
    ) -> Result<PublishTicket, PublishError> {
        if expected_stream.is_empty() || expected_stream.len() > MAX_META_LEN {
            return Err(PublishError::InvalidInput(
                "expected_stream must be 1..=128 bytes",
            ));
        }
        if let Some(domain) = expected_domain
            && (domain.is_empty() || domain.len() > MAX_META_LEN)
        {
            return Err(PublishError::InvalidInput(
                "expected_domain must be 1..=128 bytes",
            ));
        }
        if self.in_flight >= self.max_in_flight {
            return Err(PublishError::QueueFull);
        }

        let token = self.next_token;
        let idx = (token as usize) & self.mask;
        let slot = &mut self.slots[idx];
        if !matches!(slot.state, SlotState::Empty) {
            return Err(PublishError::QueueFull);
        }

        self.next_token = self.next_token.wrapping_add(1).max(1);
        slot.token = token;
        slot.generation = self.generation;
        slot.stream[..expected_stream.len()].copy_from_slice(expected_stream);
        slot.stream_len = expected_stream.len() as u8;
        match expected_domain {
            Some(domain) => {
                slot.domain[..domain.len()].copy_from_slice(domain);
                slot.domain_len = domain.len() as u8;
                slot.has_domain = true;
            }
            None => {
                slot.domain_len = 0;
                slot.has_domain = false;
            }
        }
        slot.waker = None;
        slot.state = SlotState::Pending;
        self.in_flight += 1;
        Ok(PublishTicket {
            token,
            generation: self.generation,
            publisher_id: self.id,
        })
    }

    /// Returns whether `ticket` belongs to this table and is currently pending.
    #[inline]
    pub fn is_pending(&self, ticket: PublishTicket) -> bool {
        self.owns(ticket) && self.expected(ticket.token, ticket.generation).is_some()
    }

    /// Returns the expected stream and optional domain for a pending slot.
    pub fn expected(&self, token: u64, generation: u64) -> Option<(&[u8], Option<&[u8]>)> {
        let slot = &self.slots[(token as usize) & self.mask];
        if !slot.matches(token, generation) || !matches!(slot.state, SlotState::Pending) {
            return None;
        }
        let stream = &slot.stream[..usize::from(slot.stream_len)];
        let domain = slot
            .has_domain
            .then(|| &slot.domain[..usize::from(slot.domain_len)]);
        Some((stream, domain))
    }

    /// Resolves a pending slot and wakes its waiting task.
    pub fn resolve(
        &mut self,
        token: u64,
        generation: u64,
        result: Result<ConfirmedAck, PublishError>,
    ) -> bool {
        let slot = &mut self.slots[(token as usize) & self.mask];
        if !slot.matches(token, generation) || !matches!(slot.state, SlotState::Pending) {
            return false;
        }
        slot.state = SlotState::Done(result);
        if let Some(waker) = slot.waker.take() {
            self.waker_count -= 1;
            waker.wake();
        }
        true
    }

    /// Registers or refreshes the waiter waker for a pending slot.
    pub fn set_waker(&mut self, ticket: PublishTicket, waker: &Waker) -> bool {
        if !self.owns(ticket) {
            return false;
        }
        let slot = &mut self.slots[(ticket.token as usize) & self.mask];
        if !slot.matches(ticket.token, ticket.generation) || !matches!(slot.state, SlotState::Pending)
        {
            return false;
        }
        match &slot.waker {
            Some(existing) if existing.will_wake(waker) => {}
            Some(_) => slot.waker = Some(waker.clone()),
            None => {
                slot.waker = Some(waker.clone());
                self.waker_count += 1;
            }
        }
        true
    }

    /// Takes the completed result from a slot and releases it back to `Empty`.
    pub fn take_done(
        &mut self,
        ticket: PublishTicket,
    ) -> Option<Result<ConfirmedAck, PublishError>> {
        if !self.owns(ticket) {
            return None;
        }
        let slot = &mut self.slots[(ticket.token as usize) & self.mask];
        if !slot.matches(ticket.token, ticket.generation) || !matches!(slot.state, SlotState::Done(_))
        {
            return None;
        }
        let SlotState::Done(result) = std::mem::replace(&mut slot.state, SlotState::Empty) else {
            unreachable!()
        };
        if slot.waker.take().is_some() {
            self.waker_count -= 1;
        }
        slot.clear();
        self.in_flight -= 1;
        Some(result)
    }

    /// Cancels and frees a slot matching the exact ticket.
    pub fn cancel(&mut self, ticket: PublishTicket) -> bool {
        if !self.owns(ticket) {
            return false;
        }
        let slot = &mut self.slots[(ticket.token as usize) & self.mask];
        if !slot.matches(ticket.token, ticket.generation) || matches!(slot.state, SlotState::Empty)
        {
            return false;
        }
        let waker = slot.waker.take();
        if waker.is_some() {
            self.waker_count -= 1;
        }
        slot.clear();
        self.in_flight -= 1;
        if let Some(waker) = waker {
            waker.wake();
        }
        true
    }

    /// Transitions every pending slot to `Done(Err(make_err()))` and wakes it.
    pub fn fail_all(&mut self, make_err: impl Fn() -> PublishError) {
        for slot in &mut self.slots {
            if matches!(slot.state, SlotState::Pending) {
                slot.state = SlotState::Done(Err(make_err()));
                if let Some(waker) = slot.waker.take() {
                    self.waker_count -= 1;
                    waker.wake();
                }
            }
        }
    }

    /// Wakes the pending waiter registered on the exact ticket slot.
    pub fn wake_slot(&mut self, ticket: PublishTicket) -> bool {
        if !self.owns(ticket) {
            return false;
        }
        let slot = &mut self.slots[(ticket.token as usize) & self.mask];
        if !slot.matches(ticket.token, ticket.generation) || !matches!(slot.state, SlotState::Pending)
        {
            return false;
        }
        if let Some(waker) = slot.waker.take() {
            self.waker_count -= 1;
            waker.wake();
            return true;
        }
        false
    }

    /// Clears any registered waker for a pending slot while retaining the slot itself.
    pub fn clear_waker(&mut self, ticket: PublishTicket) -> bool {
        if !self.owns(ticket) {
            return false;
        }
        let slot = &mut self.slots[(ticket.token as usize) & self.mask];
        if !slot.matches(ticket.token, ticket.generation) || !matches!(slot.state, SlotState::Pending)
        {
            return false;
        }
        if slot.waker.take().is_some() {
            self.waker_count -= 1;
            return true;
        }
        false
    }

    /// Wakes one surviving pending waiter so socket readiness polling is never stranded.
    pub fn wake_any_pending(&mut self) -> bool {
        if self.waker_count == 0 {
            return false;
        }
        let len = self.slots.len();
        let start = (self.next_token.wrapping_sub(self.in_flight as u64) as usize) & self.mask;
        for offset in 0..len {
            let slot = &self.slots[(start + offset) & self.mask];
            if matches!(slot.state, SlotState::Pending)
                && let Some(waker) = &slot.waker
            {
                waker.wake_by_ref();
                return true;
            }
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::SlotTable;
    use crate::client::{ConfirmedAck, PublishError, PublishTicket};

    #[test]
    fn slot_table_rejects_collision_and_stale_generation() {
        let mut table = SlotTable::new(2);
        let mut other = SlotTable::new(2);
        assert_eq!(table.capacity(), 2);
        let t1 = table.allocate(b"metrics", Some(b"hub")).unwrap();
        let t2 = table.allocate(b"metrics", None).unwrap();
        let foreign = other.allocate(b"metrics", None).unwrap();
        assert_ne!(t1, foreign);
        assert!(!table.owns(foreign));
        assert!(!table.is_pending(foreign));
        assert!(!table.cancel(foreign));
        assert!(matches!(
            table.allocate(b"metrics", None),
            Err(PublishError::QueueFull)
        ));
        assert_eq!(
            table.expected(t1.token, t1.generation),
            Some((b"metrics".as_slice(), Some(b"hub".as_slice())))
        );
        let stale_ack = ConfirmedAck {
            sequence: 1,
            duplicate: false,
        };
        let good_ack = ConfirmedAck {
            sequence: 42,
            duplicate: true,
        };
        assert!(!table.resolve(t1.token, t1.generation + 1, Ok(stale_ack)));
        assert!(table.resolve(t1.token, t1.generation, Ok(good_ack)));
        assert!(table.take_done(foreign).is_none());
        assert_eq!(table.take_done(t1).unwrap().unwrap(), good_ack);
        assert_eq!(table.in_flight(), 1);
        assert!(table.cancel(t2));
        assert!(!table.cancel(t2));
        assert_eq!(table.in_flight(), 0);
        assert!(other.cancel(foreign));
    }

    #[test]
    fn fail_all_transitions_pending_slots_and_preserves_count_until_drained() {
        let mut table = SlotTable::new(4);
        let t1 = table.allocate(b"metrics", None).unwrap();
        let t2 = table.allocate(b"metrics", None).unwrap();
        table.fail_all(|| PublishError::Disconnected);
        assert_eq!(table.in_flight(), 2);
        assert!(matches!(
            table.take_done(t1),
            Some(Err(PublishError::Disconnected))
        ));
        assert!(matches!(
            table.take_done(t2),
            Some(Err(PublishError::Disconnected))
        ));
        assert_eq!(table.in_flight(), 0);
    }

    #[test]
    fn waker_count_and_wake_slot_track_exact_lifecycle() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use std::task::{Wake, Waker};

        struct Counter(AtomicUsize);
        impl Wake for Counter {
            fn wake(self: Arc<Self>) {
                self.0.fetch_add(1, Ordering::Relaxed);
            }
            fn wake_by_ref(self: &Arc<Self>) {
                self.0.fetch_add(1, Ordering::Relaxed);
            }
        }

        let mut table = SlotTable::new(4);
        let mut other = SlotTable::new(4);
        let c1 = Arc::new(Counter(AtomicUsize::new(0)));
        let c2 = Arc::new(Counter(AtomicUsize::new(0)));
        let w1 = Waker::from(c1.clone());
        let w2 = Waker::from(c2.clone());

        let t1 = table.allocate(b"metrics", None).unwrap();
        let t2 = table.allocate(b"metrics", None).unwrap();
        let foreign = other.allocate(b"metrics", None).unwrap();
        assert_eq!(table.waker_count, 0);
        assert!(!table.wake_any_pending());
        assert_eq!(c1.0.load(Ordering::Relaxed), 0);

        assert!(!table.set_waker(foreign, &w2));
        assert!(table.set_waker(t1, &w1));
        assert!(table.set_waker(t1, &w1));
        assert_eq!(table.waker_count, 1);
        assert!(table.set_waker(t2, &w2));
        assert_eq!(table.waker_count, 2);

        // Replacing an existing waker keeps count unchanged.
        assert!(table.set_waker(t1, &w2));
        assert_eq!(table.waker_count, 2);
        assert!(table.set_waker(t1, &w1));
        assert_eq!(table.waker_count, 2);

        // Clearing t1's waker retains the slot while wake_any_pending skips to t2.
        assert!(!table.clear_waker(foreign));
        assert!(table.clear_waker(t1));
        assert!(!table.clear_waker(t1));
        assert_eq!(table.waker_count, 1);
        assert!(table.is_pending(t1));
        assert!(table.wake_any_pending());
        assert_eq!(c1.0.load(Ordering::Relaxed), 0);
        assert_eq!(c2.0.load(Ordering::Relaxed), 1);

        // Re-register t1 and verify wake_slot consumes it once.
        assert!(table.set_waker(t1, &w1));
        assert_eq!(table.waker_count, 2);
        assert!(!table.wake_slot(foreign));
        assert!(!table.wake_slot(PublishTicket {
            generation: t1.generation + 1,
            ..t1
        }));
        assert!(table.wake_slot(t1));
        assert!(!table.wake_slot(t1));
        assert_eq!(table.waker_count, 1);
        assert_eq!(c1.0.load(Ordering::Relaxed), 1);

        assert!(table.cancel(t2));
        assert_eq!(c2.0.load(Ordering::Relaxed), 2);
        assert!(table.cancel(t1));
        assert_eq!(c1.0.load(Ordering::Relaxed), 1);
        assert_eq!(table.waker_count, 0);
        assert!(other.cancel(foreign));
    }

    #[test]
    fn can_allocate_returns_false_on_head_of_line_slot_collision() {
        let mut table = SlotTable::new(4);
        let t1 = table.allocate(b"metrics", None).unwrap();
        let t2 = table.allocate(b"metrics", None).unwrap();
        let t3 = table.allocate(b"metrics", None).unwrap();
        let t4 = table.allocate(b"metrics", None).unwrap();
        assert!(!table.can_allocate());

        // Free slot t2, leaving t1 occupied right at next_token % mask.
        assert!(table.cancel(t2));
        assert!(table.in_flight() < table.capacity());
        assert!(!table.can_allocate());
        assert!(matches!(
            table.allocate(b"metrics", None),
            Err(PublishError::QueueFull)
        ));

        // Freeing the head-of-line slot restores allocation capacity.
        assert!(table.cancel(t1));
        assert!(table.can_allocate());
        let t5 = table.allocate(b"metrics", None).unwrap();
        assert!(t5.token > t4.token);
        assert!(table.cancel(t3));
        assert!(table.cancel(t4));
        assert!(table.cancel(t5));
        assert_eq!(table.in_flight(), 0);
    }

    #[test]
    fn non_power_of_two_capacity_enforces_exact_cap() {
        let mut table = SlotTable::new(3);
        assert_eq!(table.capacity(), 3);
        let t1 = table.allocate(b"metrics", None).unwrap();
        let t2 = table.allocate(b"metrics", None).unwrap();
        let t3 = table.allocate(b"metrics", None).unwrap();
        assert!(!table.can_allocate());
        let err = table.allocate(b"metrics", None).unwrap_err();
        assert!(matches!(err, PublishError::QueueFull));
        assert!(table.cancel(t1));
        assert!(table.can_allocate());
        let t4 = table.allocate(b"metrics", None).unwrap();
        assert!(table.cancel(t2));
        assert!(table.cancel(t3));
        assert!(table.cancel(t4));
        assert_eq!(table.in_flight(), 0);
    }
}
