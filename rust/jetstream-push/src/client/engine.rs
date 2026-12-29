// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation write coalescing, vectored flushing, and frame dispatch.

use std::{
    collections::VecDeque,
    task::{Context, Poll},
};

use bytes::Bytes;

use super::{
    ConfirmedAck, INLINE_PAYLOAD_LIMIT, PublishError, PublishTicket, PublisherConfig,
    handshake::{HandshakeOutput, Stream},
};
use crate::{
    protocol::{self, HpubHeaderMeta, write_hpub_header_with_meta},
    slots::SlotTable,
};

const COALESCE_FLUSH_BYTES: usize = 16 * 1024;

pub(super) enum PendingWrite {
    Inline(usize),
    Payload { data: Bytes, offset: usize },
    Crlf(u8),
}

pub(super) struct PublisherInner {
    pub(super) config: PublisherConfig,
    pub(super) stream: Option<Stream>,
    pub(super) slots: SlotTable,
    pub(super) inbox_prefix: [u8; 64],
    pub(super) inbox_prefix_len: usize,
    pub(super) effective_max_payload: usize,
    pub(super) write_buf: Box<[u8]>,
    pub(super) write_start: usize,
    pub(super) write_end: usize,
    pub(super) pending_writes: VecDeque<PendingWrite>,
    pub(super) read_buf: Box<[u8]>,
    pub(super) read_start: usize,
    pub(super) read_end: usize,
    pub(super) pending_pongs: u32,
    pub(super) needs_flush: bool,
    capacity_waker: Option<std::task::Waker>,
    io_owner: Option<(u64, u64)>,
    flush_pending: bool,
    coalesce_yielded: bool,
}

impl PublisherInner {
    pub(super) fn new(
        config: PublisherConfig,
        slots: SlotTable,
        hs: HandshakeOutput,
    ) -> Result<Self, PublishError> {
        let write_cap = config.write_buf_capacity.max(1024);
        let read_cap = config.read_buf_capacity.max(1024);
        let mut read_buf = vec![0u8; read_cap].into_boxed_slice();
        if hs.leftover.len() > read_buf.len() {
            return Err(PublishError::Protocol(
                "leftover handshake bytes exceed read buffer",
            ));
        }
        read_buf[..hs.leftover.len()].copy_from_slice(&hs.leftover);
        let pending_cap = slots.capacity().saturating_mul(3).saturating_add(4);
        Ok(Self {
            config,
            stream: Some(hs.stream),
            slots,
            inbox_prefix: hs.inbox_prefix,
            inbox_prefix_len: hs.inbox_prefix_len,
            effective_max_payload: hs.effective_max_payload,
            write_buf: vec![0u8; write_cap].into_boxed_slice(),
            write_start: 0,
            write_end: 0,
            pending_writes: VecDeque::with_capacity(pending_cap),
            read_buf,
            read_start: 0,
            read_end: hs.leftover.len(),
            pending_pongs: 0,
            needs_flush: false,
            capacity_waker: None,
            io_owner: None,
            flush_pending: false,
            coalesce_yielded: false,
        })
    }

    pub(super) fn install_handshake(&mut self, hs: HandshakeOutput) -> Result<(), PublishError> {
        if hs.leftover.len() > self.read_buf.len() {
            return Err(PublishError::Protocol(
                "leftover handshake bytes exceed read buffer",
            ));
        }
        self.read_buf[..hs.leftover.len()].copy_from_slice(&hs.leftover);
        self.read_start = 0;
        self.read_end = hs.leftover.len();
        self.inbox_prefix = hs.inbox_prefix;
        self.inbox_prefix_len = hs.inbox_prefix_len;
        self.effective_max_payload = hs.effective_max_payload;
        self.needs_flush = false;
        self.stream = Some(hs.stream);
        Ok(())
    }

    pub(super) fn disconnect_with(&mut self, make_err: impl Fn() -> PublishError) {
        self.stream = None;
        self.write_start = 0;
        self.write_end = 0;
        self.pending_writes.clear();
        self.read_start = 0;
        self.read_end = 0;
        self.pending_pongs = 0;
        self.needs_flush = false;
        self.io_owner = None;
        self.flush_pending = false;
        self.coalesce_yielded = false;
        self.wake_capacity_waker();
        self.slots.fail_all(make_err);
    }

    pub(super) fn disconnect_io(&mut self, err: std::io::Error) {
        let (kind, msg) = (err.kind(), err.to_string());
        self.disconnect_with(|| PublishError::Io(std::io::Error::new(kind, msg.clone())));
    }

    pub(super) fn compact_write_buf(&mut self) {
        if self.write_start == self.write_end {
            self.write_start = 0;
            self.write_end = 0;
        } else if self.write_start > 0 {
            self.write_buf
                .copy_within(self.write_start..self.write_end, 0);
            self.write_end -= self.write_start;
            self.write_start = 0;
        }
    }

    pub(super) fn push_inline_entry(&mut self, len: usize) {
        if let Some(PendingWrite::Inline(n)) = self.pending_writes.back_mut() {
            *n += len;
        } else {
            self.pending_writes.push_back(PendingWrite::Inline(len));
        }
    }

    #[inline]
    fn has_unsent_writes(&self) -> bool {
        self.write_start < self.write_end
            || !self.pending_writes.is_empty()
            || self.pending_pongs > 0
            || self.needs_flush
    }

    #[inline]
    pub(super) fn wake_capacity_waker(&mut self) {
        if let Some(waker) = self.capacity_waker.take() {
            waker.wake();
        }
    }

    #[inline]
    pub(super) fn set_capacity_waker(&mut self, waker: &std::task::Waker) {
        match &self.capacity_waker {
            Some(existing) if existing.will_wake(waker) => {}
            _ => self.capacity_waker = Some(waker.clone()),
        }
    }

    #[inline]
    fn unsent_inline_bytes(&self) -> usize {
        self.write_end - self.write_start
    }

    #[inline]
    fn notify_owner_of_write(&mut self) {
        if let Some((ot, og)) = self.io_owner
            && !self.flush_pending
        {
            self.flush_pending = true;
            self.slots.wake_slot(ot, og);
        }
    }

    #[inline]
    fn finish_owner_and_wake(&mut self, ticket: PublishTicket) {
        if self.io_owner == Some((ticket.token, ticket.generation)) {
            self.io_owner = None;
            self.flush_pending = false;
            self.coalesce_yielded = false;
            if self.slots.in_flight() > 0 {
                self.slots.wake_any_pending();
            }
        }
    }

    #[inline]
    pub(super) fn take_done_and_handoff(
        &mut self,
        ticket: PublishTicket,
    ) -> Option<Result<ConfirmedAck, PublishError>> {
        let res = self.slots.take_done(ticket.token, ticket.generation)?;
        self.finish_owner_and_wake(ticket);
        self.wake_capacity_waker();
        Some(res)
    }

    pub(super) fn release_owner(&mut self, ticket: PublishTicket) {
        if self.io_owner == Some((ticket.token, ticket.generation)) {
            self.io_owner = None;
            self.flush_pending = false;
            self.coalesce_yielded = false;
            if self.slots.in_flight() > 0
                && !self
                    .slots
                    .wake_any_pending_except((ticket.token, ticket.generation))
            {
                self.slots.wake_any_pending();
            }
        }
    }

    pub(super) fn cancel(&mut self, ticket: PublishTicket) {
        let was_owner = self.io_owner == Some((ticket.token, ticket.generation));
        if was_owner {
            self.io_owner = None;
            self.flush_pending = false;
            self.coalesce_yielded = false;
        }
        let freed = self.slots.cancel(ticket.token, ticket.generation);
        if freed {
            self.wake_capacity_waker();
        }
        if self.io_owner.is_none() && self.slots.in_flight() > 0 {
            self.slots.wake_any_pending();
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
        if self.io_owner.is_none() {
            self.io_owner = Some(key);
            self.flush_pending = false;
            self.coalesce_yielded = false;
        }
        if self.io_owner == Some(key) {
            if !self.flush_pending
                && self.has_unsent_writes()
                && self.unsent_inline_bytes() < COALESCE_FLUSH_BYTES
                && self.pending_writes.is_empty()
                && !self.coalesce_yielded
                && self.slots.in_flight() > 0
            {
                self.coalesce_yielded = true;
                if !self.slots.set_waker(key.0, key.1, cx.waker()) {
                    self.finish_owner_and_wake(ticket);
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
                self.finish_owner_and_wake(ticket);
                return Poll::Ready(Err(PublishError::UnexpectedAck));
            }
            return Poll::Pending;
        }
        if self.has_unsent_writes() && !self.flush_pending {
            self.flush_pending = true;
            if let Some((ot, og)) = self.io_owner {
                self.slots.wake_slot(ot, og);
            }
        }
        if !self.slots.set_waker(key.0, key.1, cx.waker()) {
            return Poll::Ready(Err(PublishError::UnexpectedAck));
        }
        Poll::Pending
    }

    fn prepare_enqueue(
        &mut self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload_len: usize,
    ) -> Result<(PublishTicket, HpubHeaderMeta), PublishError> {
        if self.stream.is_none() {
            return Err(PublishError::Disconnected);
        }
        if payload_len > self.effective_max_payload {
            return Err(PublishError::PayloadTooLarge);
        }
        protocol::validate_token_bytes(subject)
            .map_err(|_| PublishError::InvalidInput("subject"))?;
        protocol::validate_token_bytes(msg_id).map_err(|_| PublishError::InvalidInput("msg_id"))?;
        protocol::validate_token_bytes(expected_stream)
            .map_err(|_| PublishError::InvalidInput("expected_stream"))?;
        let ticket = self.slots.allocate(expected_stream, expected_domain)?;
        let meta = HpubHeaderMeta::new(
            subject.len(),
            self.inbox_prefix_len,
            ticket.token,
            msg_id.len(),
            expected_stream.len(),
            payload_len,
        )
        .map_err(|_| {
            self.slots.cancel(ticket.token, ticket.generation);
            PublishError::Protocol("header encode failed")
        })?;
        Ok((ticket, meta))
    }

    fn write_inline_frame(
        &mut self,
        ticket: PublishTicket,
        subject: &[u8],
        msg_id: &[u8],
        expected_stream: &[u8],
        payload: &[u8],
        meta: &HpubHeaderMeta,
    ) -> Result<(), PublishError> {
        let inline_total = meta.wire_header_len + payload.len() + 2;
        if self.write_buf.len() - self.write_end < inline_total {
            self.compact_write_buf();
        }
        let start = self.write_end;
        let written = write_hpub_header_with_meta(
            &mut self.write_buf[start..],
            subject,
            &self.inbox_prefix[..self.inbox_prefix_len],
            msg_id,
            expected_stream,
            meta,
        )
        .map_err(|_| {
            self.slots.cancel(ticket.token, ticket.generation);
            PublishError::Protocol("header encode failed")
        })?;
        let p_start = start + written;
        let p_end = p_start + payload.len();
        self.write_buf[p_start..p_end].copy_from_slice(payload);
        self.write_buf[p_end..p_end + 2].copy_from_slice(b"\r\n");
        self.write_end = p_end + 2;
        if !self.pending_writes.is_empty() {
            self.push_inline_entry(written + payload.len() + 2);
        }
        self.notify_owner_of_write();
        Ok(())
    }

    pub(super) fn is_connected(&self) -> bool {
        self.stream.is_some()
    }

    pub(super) fn has_capacity(&self, needed_write_bytes: usize) -> bool {
        if needed_write_bytes > self.write_buf.len() {
            return false;
        }
        let free = self.write_buf.len() - (self.write_end - self.write_start);
        free >= needed_write_bytes
            && self.pending_writes.len() + 4 <= self.pending_writes.capacity()
            && self.slots.can_allocate()
    }

    pub(super) fn wake_owner_or_pending(&mut self) {
        if let Some((ot, og)) = self.io_owner
            && self.slots.wake_slot(ot, og)
        {
            return;
        }
        if self.slots.in_flight() > 0 {
            self.slots.wake_any_pending();
        }
    }

    pub(super) fn enqueue_slice(
        &mut self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload: &[u8],
    ) -> Result<PublishTicket, PublishError> {
        if payload.len() > INLINE_PAYLOAD_LIMIT {
            return Err(PublishError::PayloadTooLarge);
        }
        let (ticket, meta) = self.prepare_enqueue(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            payload.len(),
        )?;
        let inline_total = meta
            .wire_header_len
            .saturating_add(payload.len())
            .saturating_add(2);
        if inline_total > self.write_buf.len() {
            self.slots.cancel(ticket.token, ticket.generation);
            return Err(PublishError::PayloadTooLarge);
        }
        let free = self.write_buf.len() - (self.write_end - self.write_start);
        if free < inline_total {
            self.slots.cancel(ticket.token, ticket.generation);
            return Err(PublishError::QueueFull);
        }
        self.write_inline_frame(ticket, subject, msg_id, expected_stream, payload, &meta)?;
        Ok(ticket)
    }

    pub(super) fn enqueue(
        &mut self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload: Bytes,
    ) -> Result<PublishTicket, PublishError> {
        let (ticket, meta) = self.prepare_enqueue(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            payload.len(),
        )?;
        let inline_total = meta
            .wire_header_len
            .saturating_add(payload.len())
            .saturating_add(2);
        let free = self.write_buf.len() - (self.write_end - self.write_start);
        if payload.len() <= INLINE_PAYLOAD_LIMIT && free >= inline_total {
            self.write_inline_frame(ticket, subject, msg_id, expected_stream, &payload, &meta)?;
            return Ok(ticket);
        }
        let hdr_len = meta.wire_header_len;
        if hdr_len > self.write_buf.len() {
            self.slots.cancel(ticket.token, ticket.generation);
            return Err(PublishError::PayloadTooLarge);
        }
        if free < hdr_len || self.pending_writes.len() + 4 > self.pending_writes.capacity() {
            self.slots.cancel(ticket.token, ticket.generation);
            return Err(PublishError::QueueFull);
        }
        if self.pending_writes.is_empty() && self.write_start < self.write_end {
            let existing = self.write_end - self.write_start;
            self.pending_writes
                .push_back(PendingWrite::Inline(existing));
        }
        if self.write_buf.len() - self.write_end < hdr_len {
            self.compact_write_buf();
        }
        let written = write_hpub_header_with_meta(
            &mut self.write_buf[self.write_end..],
            subject,
            &self.inbox_prefix[..self.inbox_prefix_len],
            msg_id,
            expected_stream,
            &meta,
        )
        .map_err(|_| {
            self.slots.cancel(ticket.token, ticket.generation);
            PublishError::Protocol("header encode failed")
        })?;
        self.write_end += written;
        self.push_inline_entry(written);
        if !payload.is_empty() {
            self.pending_writes.push_back(PendingWrite::Payload {
                data: payload,
                offset: 0,
            });
        }
        self.pending_writes.push_back(PendingWrite::Crlf(0));
        self.notify_owner_of_write();
        Ok(ticket)
    }
}
