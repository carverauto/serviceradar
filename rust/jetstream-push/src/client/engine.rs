// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation write coalescing, vectored flushing, and frame dispatch.

use std::{collections::VecDeque, rc::Rc};

use bytes::Bytes;

use super::{
    INLINE_PAYLOAD_LIMIT, PublishError, PublishTicket, PublisherConfig,
    driver::IoOwner,
    handshake::{HandshakeOutput, Stream},
    waiters::CapacityWaiterTable,
};
use crate::{
    protocol::{self, HpubHeaderMeta, write_hpub_header_with_meta},
    slots::SlotTable,
};

pub(super) const COALESCE_FLUSH_BYTES: usize = 16 * 1024;
const PENDING_WRITE_HEADROOM: usize = 4;

pub(super) enum PendingWrite {
    Inline(usize),
    Payload { data: Bytes, offset: usize },
    Crlf(u8),
}

pub(super) struct PublisherInner {
    pub(super) config: PublisherConfig,
    pub(super) stream: Option<Stream>,
    pub(super) slots: SlotTable,
    pub(super) inbox_prefix: [u8; 160],
    pub(super) inbox_prefix_len: usize,
    pub(super) broker_max_payload: Option<usize>,
    pub(super) write_buf: Box<[u8]>,
    pub(super) write_start: usize,
    pub(super) write_end: usize,
    pub(super) pending_writes: VecDeque<PendingWrite>,
    pub(super) read_buf: Box<[u8]>,
    pub(super) read_start: usize,
    pub(super) read_end: usize,
    pub(super) pending_pongs: u32,
    pub(super) needs_flush: bool,
    pub(super) capacity_waiters: CapacityWaiterTable,
    pub(super) idle_active: bool,
    pub(super) idle_waker: Option<std::task::Waker>,
    pub(super) io_owner: Option<IoOwner>,
    pub(super) flush_pending: bool,
    pub(super) coalesce_yielded: bool,
    pub(super) reconnecting: bool,
    pub(super) reconnect_done: Rc<tokio::sync::Notify>,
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
        let slot_cap = slots.capacity();
        let pending_cap = slot_cap
            .saturating_mul(3)
            .saturating_add(PENDING_WRITE_HEADROOM);
        Ok(Self {
            config,
            stream: Some(hs.stream),
            slots,
            inbox_prefix: hs.inbox_prefix,
            inbox_prefix_len: hs.inbox_prefix_len,
            broker_max_payload: hs.broker_max_payload,
            write_buf: vec![0u8; write_cap].into_boxed_slice(),
            write_start: 0,
            write_end: 0,
            pending_writes: VecDeque::with_capacity(pending_cap),
            read_buf,
            read_start: 0,
            read_end: hs.leftover.len(),
            pending_pongs: 0,
            needs_flush: false,
            capacity_waiters: CapacityWaiterTable::new(slot_cap),
            idle_active: false,
            idle_waker: None,
            io_owner: None,
            flush_pending: false,
            coalesce_yielded: false,
            reconnecting: false,
            reconnect_done: Rc::new(tokio::sync::Notify::new()),
        })
    }

    pub(super) fn broker_max_payload(&self) -> Option<usize> {
        self.broker_max_payload
    }

    pub(super) fn max_payload_for(&self, stream_len: usize, msg_id_len: usize) -> usize {
        self.max_payload_for_with_headers(stream_len, msg_id_len, &[])
    }

    pub(super) fn max_payload_for_with_headers(
        &self,
        stream_len: usize,
        msg_id_len: usize,
        extra_headers: &[(&[u8], &[u8])],
    ) -> usize {
        let Some(meta_len) =
            protocol::hpub_meta_len_with_headers(msg_id_len, stream_len, extra_headers)
        else {
            return 0;
        };
        match self.broker_max_payload {
            Some(broker_limit) => self
                .config
                .max_payload_bytes
                .min(broker_limit.saturating_sub(meta_len)),
            None => self.config.max_payload_bytes,
        }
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
        self.broker_max_payload = hs.broker_max_payload;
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
        self.clear_owner();
        self.capacity_waiters.wake_all();
        if let Some(waker) = self.idle_waker.take() {
            waker.wake();
        }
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
    pub(super) fn has_unsent_writes(&self) -> bool {
        self.write_start < self.write_end
            || !self.pending_writes.is_empty()
            || self.pending_pongs > 0
            || self.needs_flush
    }

    #[inline]
    pub(super) fn unsent_inline_bytes(&self) -> usize {
        self.write_end - self.write_start
    }

    #[allow(clippy::too_many_arguments)]
    fn prepare_enqueue(
        &mut self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload_len: usize,
    ) -> Result<(PublishTicket, HpubHeaderMeta), PublishError> {
        if self.stream.is_none() {
            return Err(PublishError::Disconnected);
        }
        if payload_len > self.config.max_payload_bytes {
            return Err(PublishError::PayloadTooLarge);
        }
        protocol::validate_token_bytes(subject)
            .map_err(|_| PublishError::InvalidInput("subject"))?;
        protocol::validate_token_bytes(msg_id).map_err(|_| PublishError::InvalidInput("msg_id"))?;
        protocol::validate_token_bytes(expected_stream)
            .map_err(|_| PublishError::InvalidInput("expected_stream"))?;
        protocol::validate_extra_headers(extra_headers)
            .map_err(|_| PublishError::InvalidInput("extra_headers"))?;
        let total_len = protocol::hpub_total_len_with_headers(
            msg_id.len(),
            expected_stream.len(),
            extra_headers,
            payload_len,
        )
        .ok_or(PublishError::PayloadTooLarge)?;
        if self
            .broker_max_payload
            .is_some_and(|broker_limit| total_len > broker_limit)
        {
            return Err(PublishError::PayloadTooLarge);
        }
        let ticket = self.slots.allocate(expected_stream, expected_domain)?;
        let meta = HpubHeaderMeta::with_extra_headers(
            subject.len(),
            self.inbox_prefix_len,
            ticket.token,
            msg_id.len(),
            expected_stream.len(),
            extra_headers,
            payload_len,
        )
        .map_err(|_| {
            self.slots.cancel(ticket);
            PublishError::Protocol("header encode failed")
        })?;
        Ok((ticket, meta))
    }

    #[allow(clippy::too_many_arguments)]
    fn write_inline_frame(
        &mut self,
        ticket: PublishTicket,
        subject: &[u8],
        msg_id: &[u8],
        expected_stream: &[u8],
        extra_headers: &[(&[u8], &[u8])],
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
            extra_headers,
            meta,
        )
        .map_err(|_| {
            self.slots.cancel(ticket);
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

    #[inline]
    pub(super) fn free_write_bytes(&self) -> usize {
        self.write_buf.len() - (self.write_end - self.write_start)
    }

    #[inline]
    pub(super) fn has_pending_write_headroom(&self) -> bool {
        self.pending_writes.len() + PENDING_WRITE_HEADROOM <= self.pending_writes.capacity()
    }

    pub(super) fn has_capacity(&self, needed_write_bytes: usize) -> bool {
        needed_write_bytes <= self.write_buf.len()
            && self.free_write_bytes() >= needed_write_bytes
            && self.has_pending_write_headroom()
            && self.slots.can_allocate()
    }

    pub(super) fn enqueue_slice_with_headers(
        &mut self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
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
            extra_headers,
            payload.len(),
        )?;
        let inline_total = meta
            .wire_header_len
            .saturating_add(payload.len())
            .saturating_add(2);
        if inline_total > self.write_buf.len() {
            self.slots.cancel(ticket);
            return Err(PublishError::PayloadTooLarge);
        }
        if self.free_write_bytes() < inline_total || !self.has_pending_write_headroom() {
            self.slots.cancel(ticket);
            return Err(PublishError::QueueFull);
        }
        self.write_inline_frame(
            ticket,
            subject,
            msg_id,
            expected_stream,
            extra_headers,
            payload,
            &meta,
        )?;
        Ok(ticket)
    }

    pub(super) fn enqueue_with_headers(
        &mut self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
    ) -> Result<PublishTicket, PublishError> {
        let (ticket, meta) = self.prepare_enqueue(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            extra_headers,
            payload.len(),
        )?;
        let inline_total = meta
            .wire_header_len
            .saturating_add(payload.len())
            .saturating_add(2);
        let free = self.free_write_bytes();
        let pending_ok = self.has_pending_write_headroom();
        if payload.len() <= INLINE_PAYLOAD_LIMIT && free >= inline_total && pending_ok {
            self.write_inline_frame(
                ticket,
                subject,
                msg_id,
                expected_stream,
                extra_headers,
                &payload,
                &meta,
            )?;
            return Ok(ticket);
        }
        let hdr_len = meta.wire_header_len;
        if hdr_len > self.write_buf.len() {
            self.slots.cancel(ticket);
            return Err(PublishError::PayloadTooLarge);
        }
        if free < hdr_len || !pending_ok {
            self.slots.cancel(ticket);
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
            extra_headers,
            &meta,
        )
        .map_err(|_| {
            self.slots.cancel(ticket);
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

#[cfg(test)]
mod tests {
    use bytes::Bytes;
    use tokio::net::{TcpListener, TcpStream};

    use super::{PublisherInner, Stream};
    use crate::{
        client::{INLINE_PAYLOAD_LIMIT, PublishError, PublisherConfig, handshake::HandshakeOutput},
        slots::SlotTable,
    };

    #[tokio::test]
    async fn pending_writes_capacity_never_grows_under_cancel_churn() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (client_res, _server_res) = tokio::join!(TcpStream::connect(addr), listener.accept());
        let mut cfg = PublisherConfig::plain(addr);
        cfg.max_in_flight = 2;
        let slots = SlotTable::new(cfg.max_in_flight);
        let mut inbox_prefix = [0u8; 160];
        let prefix = b"_INBOX.test.1.";
        inbox_prefix[..prefix.len()].copy_from_slice(prefix);
        let hs = HandshakeOutput {
            stream: Stream::Plain(client_res.unwrap()),
            inbox_prefix,
            inbox_prefix_len: prefix.len(),
            broker_max_payload: Some(1024 * 1024),
            leftover: Vec::new(),
        };
        let mut inner = PublisherInner::new(cfg, slots, hs).unwrap();
        let initial_cap = inner.pending_writes.capacity();
        let large = Bytes::from_static(&[0xa5u8; INLINE_PAYLOAD_LIMIT + 1]);

        // Alternate vectored enqueue -> cancel -> enqueue_slice until QueueFull.
        loop {
            match inner.enqueue_with_headers(b"m.v1", b"metrics", None, b"id1", &[], large.clone())
            {
                Ok(t) => {
                    inner.slots.cancel(t);
                }
                Err(PublishError::QueueFull) => break,
                Err(e) => panic!("unexpected enqueue error: {e}"),
            }
            if let Ok(t) =
                inner.enqueue_slice_with_headers(b"m.v1", b"metrics", None, b"id2", &[], b"x")
            {
                inner.slots.cancel(t);
            }
        }
        assert!(matches!(
            inner.enqueue_slice_with_headers(b"m.v1", b"metrics", None, b"id3", &[], b"x"),
            Err(PublishError::QueueFull)
        ));
        assert!(matches!(
            inner.enqueue_with_headers(
                b"m.v1",
                b"metrics",
                None,
                b"id4",
                &[],
                Bytes::from_static(b"x")
            ),
            Err(PublishError::QueueFull)
        ));
        assert_eq!(inner.pending_writes.capacity(), initial_cap);
        assert_eq!(inner.slots.in_flight(), 0);
    }
}
