// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Single `io_owner` arbitration, waker handoff, and poll entry points.

use std::task::{Context, Poll, Waker};

use super::{
    ConfirmedAck, PublishError, PublishTicket,
    engine::{COALESCE_FLUSH_BYTES, PublisherInner},
};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum IoOwner {
    Ticket(u64, u64),
    Capacity(usize),
    Idle,
}

impl PublisherInner {
    #[inline]
    pub(super) fn clear_owner(&mut self) {
        self.io_owner = None;
        self.flush_pending = false;
        self.coalesce_yielded = false;
    }

    #[inline]
    pub(super) fn wake_ready_capacity_waiters(&mut self) {
        if !self.capacity_waiters.has_wakers()
            || self.pending_writes.len() + 4 > self.pending_writes.capacity()
            || !self.slots.can_allocate()
        {
            return;
        }
        let free = self.write_buf.len() - (self.write_end - self.write_start);
        self.capacity_waiters.wake_where(|needed| free >= needed);
    }

    #[inline]
    pub(super) fn wake_current_owner(&mut self) {
        match self.io_owner {
            Some(IoOwner::Ticket(ot, og)) => {
                self.slots.wake_slot(ot, og);
            }
            Some(IoOwner::Capacity(id)) => {
                self.capacity_waiters.wake_slot(id);
            }
            Some(IoOwner::Idle) => {
                if let Some(waker) = self.idle_waker.take() {
                    waker.wake();
                }
            }
            None => {}
        }
    }

    #[inline]
    pub(super) fn handoff_owner(&mut self) {
        if self.slots.wake_any_pending() || self.capacity_waiters.wake_one() {
            return;
        }
        if let Some(waker) = self.idle_waker.take() {
            waker.wake();
        }
    }

    #[inline]
    pub(super) fn notify_owner_of_write(&mut self) {
        if self.io_owner.is_some() && !self.flush_pending {
            self.flush_pending = true;
            self.wake_current_owner();
        }
    }

    #[inline]
    pub(super) fn take_done_and_handoff(
        &mut self,
        ticket: PublishTicket,
    ) -> Option<Result<ConfirmedAck, PublishError>> {
        let res = self.slots.take_done(ticket.token, ticket.generation)?;
        if self.io_owner == Some(IoOwner::Ticket(ticket.token, ticket.generation)) {
            self.clear_owner();
        }
        self.wake_ready_capacity_waiters();
        if self.io_owner.is_none() {
            self.handoff_owner();
        }
        Some(res)
    }

    pub(super) fn release_owner(&mut self, ticket: PublishTicket) {
        self.slots.clear_waker(ticket.token, ticket.generation);
        if self.io_owner == Some(IoOwner::Ticket(ticket.token, ticket.generation)) {
            self.clear_owner();
        }
        if self.io_owner.is_none() {
            self.handoff_owner();
        }
    }

    pub(super) fn cancel(&mut self, ticket: PublishTicket) {
        if self.io_owner == Some(IoOwner::Ticket(ticket.token, ticket.generation)) {
            self.clear_owner();
        }
        if self.slots.cancel(ticket.token, ticket.generation) {
            self.wake_ready_capacity_waiters();
        }
        if self.io_owner.is_none() {
            self.handoff_owner();
        }
    }

    pub(super) fn register_capacity_waiter(
        &mut self,
        needed_write_bytes: usize,
    ) -> Result<usize, PublishError> {
        self.capacity_waiters
            .register(needed_write_bytes)
            .ok_or(PublishError::QueueFull)
    }

    pub(super) fn unregister_capacity_waiter(&mut self, id: usize) {
        self.capacity_waiters.unregister(id);
        if self.io_owner == Some(IoOwner::Capacity(id)) {
            self.clear_owner();
        }
        if self.io_owner.is_none() {
            self.handoff_owner();
        }
    }

    pub(super) fn poll_capacity(
        &mut self,
        id: usize,
        needed_write_bytes: usize,
        cx: &mut Context<'_>,
    ) -> Poll<Result<(), PublishError>> {
        if !self.is_connected() {
            return Poll::Ready(Err(PublishError::Disconnected));
        }
        if self.has_capacity(needed_write_bytes) {
            return Poll::Ready(Ok(()));
        }
        let me = IoOwner::Capacity(id);
        if self.io_owner.is_none() {
            self.io_owner = Some(me);
            self.flush_pending = false;
            self.coalesce_yielded = false;
        }
        if self.io_owner == Some(me) {
            self.coalesce_yielded = false;
            self.flush_pending = false;
            self.capacity_waiters.clear_waker(id);
            self.poll_io(cx);
            if !self.is_connected() {
                return Poll::Ready(Err(PublishError::Disconnected));
            }
            if self.has_capacity(needed_write_bytes) {
                return Poll::Ready(Ok(()));
            }
            self.capacity_waiters.set_waker(id, cx.waker());
            return Poll::Pending;
        }
        if self.has_unsent_writes() && !self.flush_pending {
            self.flush_pending = true;
            self.wake_current_owner();
        }
        self.capacity_waiters.set_waker(id, cx.waker());
        Poll::Pending
    }

    #[inline]
    fn set_idle_waker(&mut self, waker: &Waker) {
        match &self.idle_waker {
            Some(existing) if existing.will_wake(waker) => {}
            _ => self.idle_waker = Some(waker.clone()),
        }
    }

    pub(super) fn poll_idle(&mut self, cx: &mut Context<'_>) -> Poll<Result<(), PublishError>> {
        if !self.is_connected() {
            self.idle_waker = None;
            if self.io_owner == Some(IoOwner::Idle) {
                self.clear_owner();
            }
            return Poll::Ready(Err(PublishError::Disconnected));
        }
        if self.io_owner.is_none() {
            self.io_owner = Some(IoOwner::Idle);
            self.flush_pending = false;
            self.coalesce_yielded = false;
        }
        if self.io_owner == Some(IoOwner::Idle) {
            self.coalesce_yielded = false;
            self.flush_pending = false;
            self.idle_waker = None;
            self.poll_io(cx);
            if !self.is_connected() {
                self.idle_waker = None;
                self.clear_owner();
                return Poll::Ready(Err(PublishError::Disconnected));
            }
            self.set_idle_waker(cx.waker());
            return Poll::Pending;
        }
        if self.has_unsent_writes() && !self.flush_pending {
            self.flush_pending = true;
            self.wake_current_owner();
        }
        self.set_idle_waker(cx.waker());
        Poll::Pending
    }

    pub(super) fn release_idle(&mut self) {
        self.idle_waker = None;
        if self.io_owner == Some(IoOwner::Idle) {
            self.clear_owner();
        }
        if self.io_owner.is_none() {
            self.handoff_owner();
        }
    }

    pub(super) fn poll_ack(
        &mut self,
        ticket: PublishTicket,
        cx: &mut Context<'_>,
    ) -> Poll<Result<ConfirmedAck, PublishError>> {
        if let Some(res) = self.take_done_and_handoff(ticket) {
            return Poll::Ready(res);
        }
        let key = (ticket.token, ticket.generation);
        if self.slots.expected(key.0, key.1).is_none() {
            return Poll::Ready(Err(PublishError::UnexpectedAck));
        }
        let me = IoOwner::Ticket(key.0, key.1);
        if self.io_owner.is_none() {
            self.io_owner = Some(me);
            self.flush_pending = false;
            self.coalesce_yielded = false;
        }
        if self.io_owner == Some(me) {
            if !self.flush_pending
                && self.has_unsent_writes()
                && self.unsent_inline_bytes() < COALESCE_FLUSH_BYTES
                && self.pending_writes.is_empty()
                && !self.coalesce_yielded
                && self.slots.in_flight() > 0
            {
                self.coalesce_yielded = true;
                if !self.slots.set_waker(key.0, key.1, cx.waker()) {
                    self.clear_owner();
                    self.handoff_owner();
                    return Poll::Ready(Err(PublishError::UnexpectedAck));
                }
                cx.waker().wake_by_ref();
                return Poll::Pending;
            }
            self.coalesce_yielded = false;
            self.flush_pending = false;
            self.poll_io(cx);
            if let Some(res) = self.take_done_and_handoff(ticket) {
                return Poll::Ready(res);
            }
            if !self.slots.set_waker(key.0, key.1, cx.waker()) {
                self.clear_owner();
                self.handoff_owner();
                return Poll::Ready(Err(PublishError::UnexpectedAck));
            }
            return Poll::Pending;
        }
        if self.has_unsent_writes() && !self.flush_pending {
            self.flush_pending = true;
            self.wake_current_owner();
        }
        if !self.slots.set_waker(key.0, key.1, cx.waker()) {
            return Poll::Ready(Err(PublishError::UnexpectedAck));
        }
        Poll::Pending
    }
}
