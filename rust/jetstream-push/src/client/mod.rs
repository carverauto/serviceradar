// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation single-threaded Tokio NATS JetStream publisher.

mod driver;
mod engine;
mod handshake;
mod io;
mod reply;
mod waiters;

use std::{cell::RefCell, future::Future, net::SocketAddr, rc::Rc, task::Poll, time::Duration};

use bytes::Bytes;
use thiserror::Error;

use crate::{slots::SlotTable, tls::TlsConfig};
use engine::PublisherInner;
use handshake::handshake;

/// Maximum payload length copied inline into the coalescing write buffer without
/// requiring caller-owned `Bytes`.
pub const INLINE_PAYLOAD_LIMIT: usize = 8192;

/// Authentication settings for connecting to a NATS server.
#[derive(Clone, Default)]
pub enum AuthConfig {
    #[default]
    None,
    Creds {
        jwt: String,
        seed: String,
    },
}

impl std::fmt::Debug for AuthConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::None => f.write_str("None"),
            Self::Creds { jwt, seed } => f
                .debug_struct("Creds")
                .field("jwt", &format_args!("[REDACTED; {} bytes]", jwt.len()))
                .field("seed", &format_args!("[REDACTED; {} bytes]", seed.len()))
                .finish(),
        }
    }
}

/// Configuration for [`Publisher`].
#[derive(Clone, Debug)]
pub struct PublisherConfig {
    pub addr: SocketAddr,
    pub server_name: Option<String>,
    pub tls: Option<TlsConfig>,
    pub auth: AuthConfig,
    pub inbox_prefix: Option<String>,
    pub max_in_flight: usize,
    pub max_payload_bytes: usize,
    pub connect_timeout: Duration,
    pub ack_timeout: Duration,
    pub write_buf_capacity: usize,
    pub read_buf_capacity: usize,
}

impl PublisherConfig {
    /// Creates a plaintext configuration targeting `addr` with default limits.
    pub fn plain(addr: SocketAddr) -> Self {
        Self {
            addr,
            server_name: None,
            tls: None,
            auth: AuthConfig::None,
            inbox_prefix: None,
            max_in_flight: 256,
            max_payload_bytes: 1024 * 1024,
            connect_timeout: Duration::from_secs(5),
            ack_timeout: Duration::from_secs(5),
            write_buf_capacity: 256 * 1024,
            read_buf_capacity: 64 * 1024,
        }
    }
}

/// Confirmed JetStream storage acknowledgement.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConfirmedAck {
    pub sequence: u64,
    pub duplicate: bool,
}

/// Correlation handle for [`Publisher::enqueue`] and [`Publisher::enqueue_slice`].
/// Only the issuing publisher and its clones can use this ticket.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PublishTicket {
    pub token: u64,
    pub generation: u64,
    pub(crate) publisher_id: u64,
}

/// Errors returned by [`Publisher`] operations.
#[derive(Debug, Error)]
pub enum PublishError {
    #[error("publish queue is full")]
    QueueFull,
    #[error("idle driver is already active")]
    IdleDriverActive,
    #[error("payload exceeds maximum allowed size")]
    PayloadTooLarge,
    #[error("invalid input: {0}")]
    InvalidInput(&'static str),
    #[error("no responders available for publish subject")]
    NoResponders,
    #[error("broker rejected publish ({code}/{err_code}): {description}")]
    BrokerError {
        code: u16,
        err_code: u16,
        description: String,
    },
    /// The ticket is unknown or the reply failed [`crate::protocol::parse_pub_ack`]
    /// validation or did not match the expected stream or configured domain.
    #[error("unexpected or mismatched PubAck")]
    UnexpectedAck,
    #[error("timed out waiting for broker response")]
    Timeout,
    #[error("disconnected from NATS server")]
    Disconnected,
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("protocol error: {0}")]
    Protocol(&'static str),
}

/// Single-threaded, pipelined, zero-allocation NATS JetStream publisher.
///
/// Clones share one connection on the worker thread. No background task
/// services the socket. Poll [`Self::drive_idle`] while waiting for new work
/// so the broker's keepalive pings receive replies between batches.
#[derive(Clone)]
pub struct Publisher {
    inner: Rc<RefCell<PublisherInner>>,
}

impl Publisher {
    /// Connects, performs TLS/auth handshake, subscribes to a unique reply inbox,
    /// and confirms readiness with a `PING`/`PONG` round-trip.
    pub async fn connect(config: PublisherConfig) -> Result<Self, PublishError> {
        let slots = SlotTable::new(config.max_in_flight);
        let generation = slots.generation();
        let hs = handshake(&config, generation).await?;
        let inner = PublisherInner::new(config, slots, hs)?;
        Ok(Self {
            inner: Rc::new(RefCell::new(inner)),
        })
    }

    pub fn generation(&self) -> u64 {
        self.inner.borrow().slots.generation()
    }

    pub fn is_connected(&self) -> bool {
        self.inner.borrow().is_connected()
    }

    pub fn in_flight(&self) -> usize {
        self.inner.borrow().slots.in_flight()
    }

    pub fn capacity(&self) -> usize {
        self.inner.borrow().slots.capacity()
    }

    /// Returns the raw `max_payload` advertised by the broker in `INFO`.
    /// This limit covers both NATS `HPUB` headers and payload bytes; use
    /// [`Self::max_payload_for`] for the usable payload ceiling.
    pub fn broker_max_payload(&self) -> Option<usize> {
        self.inner.borrow().broker_max_payload()
    }

    /// Returns the maximum usable payload byte length for a publish with
    /// `stream_len` and `msg_id_len`, accounting for `PublisherConfig::max_payload_bytes`
    /// and the broker's `INFO.max_payload` minus the exact `HPUB` header size.
    pub fn max_payload_for(&self, stream_len: usize, msg_id_len: usize) -> usize {
        self.inner.borrow().max_payload_for(stream_len, msg_id_len)
    }

    /// Returns the maximum usable payload byte length for a publish with
    /// `stream_len`, `msg_id_len`, and `extra_headers`.
    pub fn max_payload_for_with_headers(
        &self,
        stream_len: usize,
        msg_id_len: usize,
        extra_headers: &[(&[u8], &[u8])],
    ) -> usize {
        self.inner
            .borrow()
            .max_payload_for_with_headers(stream_len, msg_id_len, extra_headers)
    }

    pub fn ack_timeout(&self) -> Duration {
        self.inner.borrow().config.ack_timeout
    }

    /// Returns an upper bound on HPUB header and CRLF framing bytes for
    /// capacity checks passed to [`Self::wait_capacity`].
    pub fn header_overhead_bound(
        &self,
        subject_len: usize,
        stream_len: usize,
        msg_id_len: usize,
    ) -> usize {
        self.header_overhead_bound_with_headers(subject_len, stream_len, msg_id_len, &[])
    }

    /// Returns an upper bound on HPUB header and CRLF framing bytes including
    /// `extra_headers`, for capacity checks passed to [`Self::wait_capacity`].
    pub fn header_overhead_bound_with_headers(
        &self,
        subject_len: usize,
        stream_len: usize,
        msg_id_len: usize,
        extra_headers: &[(&[u8], &[u8])],
    ) -> usize {
        let extra_len = extra_headers.iter().fold(0usize, |acc, &(k, v)| {
            acc.saturating_add(4)
                .saturating_add(k.len())
                .saturating_add(v.len())
        });
        subject_len
            .saturating_add(stream_len)
            .saturating_add(msg_id_len)
            .saturating_add(extra_len)
            .saturating_add(self.inner.borrow().inbox_prefix_len)
            .saturating_add(128)
    }

    /// Fails all pending slots from the previous generation, opens a fresh
    /// connection, and returns the new generation number.
    pub async fn reconnect(&self) -> Result<u64, PublishError> {
        struct ReconnectGuard<'a>(&'a Publisher);
        impl Drop for ReconnectGuard<'_> {
            fn drop(&mut self) {
                let notify = {
                    let mut inner = self.0.inner.borrow_mut();
                    inner.reconnecting = false;
                    Rc::clone(&inner.reconnect_done)
                };
                notify.notify_waiters();
            }
        }
        let (config, next_gen) = {
            let mut inner = self.inner.borrow_mut();
            inner.reconnecting = true;
            inner.disconnect_with(|| PublishError::Disconnected);
            let next_gen = inner.slots.advance_generation();
            (inner.config.clone(), next_gen)
        };
        let _guard = ReconnectGuard(self);
        let hs = handshake(&config, next_gen).await?;
        let mut inner = self.inner.borrow_mut();
        if inner.slots.generation() != next_gen {
            return Err(PublishError::Disconnected);
        }
        inner.install_handshake(hs)?;
        Ok(next_gen)
    }

    /// Waits for an in-progress [`Self::reconnect`] handshake on this publisher to finish.
    pub async fn wait_reconnecting(&self) {
        let notify = {
            let inner = self.inner.borrow();
            if !inner.reconnecting {
                return;
            }
            Rc::clone(&inner.reconnect_done)
        };
        notify.notified().await;
    }

    /// Validates and queues a JetStream `HPUB` without allocating or awaiting.
    pub fn enqueue(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload: Bytes,
    ) -> Result<PublishTicket, PublishError> {
        self.enqueue_with_headers(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            &[],
            payload,
        )
    }

    /// Validates and queues a JetStream `HPUB` with additional NATS headers
    /// without allocating or awaiting.
    ///
    /// Header names must be nonempty, visible ASCII without a colon. The
    /// publisher reserves `Nats-Msg-Id` and `Nats-Expected-Stream` regardless
    /// of case. Values may not contain ASCII control characters.
    pub fn enqueue_with_headers(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
    ) -> Result<PublishTicket, PublishError> {
        self.inner.borrow_mut().enqueue_with_headers(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            extra_headers,
            payload,
        )
    }

    /// Copies the payload into the write buffer so the caller can immediately
    /// reuse the slice. Payloads above [`INLINE_PAYLOAD_LIMIT`] or frames larger
    /// than the write buffer return [`PublishError::PayloadTooLarge`]. Use
    /// [`Self::enqueue`] with owned `Bytes` for vectored writes within
    /// [`Self::max_payload_for`].
    pub fn enqueue_slice(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload: &[u8],
    ) -> Result<PublishTicket, PublishError> {
        self.enqueue_slice_with_headers(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            &[],
            payload,
        )
    }

    /// Copies the payload into the write buffer with additional NATS headers so
    /// the caller can immediately reuse all slices. The header rules in
    /// [`Self::enqueue_with_headers`] apply.
    pub fn enqueue_slice_with_headers(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: &[u8],
    ) -> Result<PublishTicket, PublishError> {
        self.inner.borrow_mut().enqueue_slice_with_headers(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            extra_headers,
            payload,
        )
    }

    /// Cancel-safe poll for `ticket` without cancelling on drop. Drives shared
    /// socket I/O as the single `io_owner` and registers the caller's waker
    /// until confirmed or failed. Callers using `poll_ack` in `select!` remain
    /// responsible for timeout enforcement, calling [`Self::release_owner`] if
    /// they stop polling `ticket` temporarily, and calling [`Self::cancel`] if
    /// they abandon `ticket`.
    pub fn poll_ack(
        &self,
        ticket: PublishTicket,
        cx: &mut std::task::Context<'_>,
    ) -> Poll<Result<ConfirmedAck, PublishError>> {
        self.inner.borrow_mut().poll_ack(ticket, cx)
    }

    /// Releases `io_owner` if held by `ticket`, clears its pending waker while
    /// retaining its slot, and hands off ownership to another active waiter.
    pub fn release_owner(&self, ticket: PublishTicket) {
        self.inner.borrow_mut().release_owner(ticket);
    }

    // The worker owns its publisher exclusively. Clones use drive_idle for admission.
    pub(crate) fn poll_idle(
        &self,
        cx: &mut std::task::Context<'_>,
    ) -> Poll<Result<(), PublishError>> {
        self.inner.borrow_mut().poll_idle(cx)
    }

    pub(crate) fn release_idle(&self) {
        self.inner.borrow_mut().release_idle();
    }

    /// Cancel-safe, zero-allocation idle keepalive driver for worker `select!` loops.
    /// Drives socket reads and responds to broker `PING`s with `PONG`s until the
    /// connection closes or the future is dropped. At most one idle driver may be
    /// active per connection (across clones); concurrent calls return
    /// [`PublishError::IdleDriverActive`].
    pub async fn drive_idle(&self) -> Result<(), PublishError> {
        {
            let mut inner = self.inner.borrow_mut();
            if !inner.is_connected() {
                return Err(PublishError::Disconnected);
            }
            if inner.idle_active {
                return Err(PublishError::IdleDriverActive);
            }
            inner.idle_active = true;
        }
        let guard = IdleOwnerGuard { publisher: self };
        std::future::poll_fn(|cx| guard.publisher.poll_idle(cx)).await
    }

    /// Drives shared socket I/O until the next publish slot, pending-write queue
    /// space, and `needed_write_bytes` of buffer space are available, the
    /// connection closes, or `ack_timeout` expires. Success reserves no capacity,
    /// so retry the enqueue.
    /// A reconnect invalidates the wait and returns [`PublishError::Disconnected`],
    /// even if the new connection already has capacity.
    ///
    /// Use [`Self::header_overhead_bound_with_headers`] for extra headers or
    /// [`Self::header_overhead_bound`] otherwise. For inline writes, add the
    /// payload length to that bound.
    /// Vectored writes keep the payload outside the buffer. Requests larger
    /// than the buffer return [`PublishError::PayloadTooLarge`]. If all
    /// preallocated waiter slots are occupied, this returns [`PublishError::QueueFull`]
    /// immediately.
    pub async fn wait_capacity(&self, needed_write_bytes: usize) -> Result<(), PublishError> {
        let (ack_timeout, waiter_id, start_gen) = {
            let mut inner = self.inner.borrow_mut();
            if !inner.is_connected() {
                return Err(PublishError::Disconnected);
            }
            if needed_write_bytes > inner.write_buf.len() {
                return Err(PublishError::PayloadTooLarge);
            }
            if inner.has_capacity(needed_write_bytes) {
                return Ok(());
            }
            let waiter_id = inner.register_capacity_waiter(needed_write_bytes)?;
            (
                inner.config.ack_timeout,
                waiter_id,
                inner.slots.generation(),
            )
        };
        let guard = CapacityWaiterGuard {
            publisher: self,
            waiter_id,
        };
        let sleep = tokio::time::sleep(ack_timeout);
        tokio::pin!(sleep);
        std::future::poll_fn(|cx| {
            let poll = {
                let mut inner = guard.publisher.inner.borrow_mut();
                if inner.slots.generation() != start_gen {
                    return Poll::Ready(Err(PublishError::Disconnected));
                }
                inner.poll_capacity(guard.waiter_id, needed_write_bytes, cx)
            };
            if poll.is_ready() {
                return poll;
            }
            if sleep.as_mut().poll(cx).is_ready() {
                return Poll::Ready(Err(PublishError::Timeout));
            }
            Poll::Pending
        })
        .await
    }

    /// Drives the shared socket until the broker confirms or rejects `ticket`.
    /// Timing out or dropping the future while pending calls [`Self::cancel`].
    /// Use [`Self::poll_ack`] to pause and resume waiting for the same ticket.
    pub async fn wait_ack(&self, ticket: PublishTicket) -> Result<ConfirmedAck, PublishError> {
        let ack_timeout = {
            let mut inner = self.inner.borrow_mut();
            if !inner.slots.owns(ticket) {
                return Err(PublishError::UnexpectedAck);
            }
            if let Some(res) = inner.take_done_and_handoff(ticket) {
                return res;
            }
            inner.config.ack_timeout
        };
        let sleep = tokio::time::sleep(ack_timeout);
        tokio::pin!(sleep);
        let mut guard = CancelGuard {
            publisher: self,
            ticket,
            active: true,
        };
        std::future::poll_fn(|cx| {
            let poll = guard.publisher.inner.borrow_mut().poll_ack(ticket, cx);
            if poll.is_ready() {
                guard.active = false;
                return poll;
            }
            if sleep.as_mut().poll(cx).is_ready() {
                return Poll::Ready(Err(PublishError::Timeout));
            }
            Poll::Pending
        })
        .await
    }

    /// Convenience helper combining [`Self::enqueue`] and [`Self::wait_ack`].
    pub async fn publish(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload: Bytes,
    ) -> Result<ConfirmedAck, PublishError> {
        let ticket = self.enqueue(subject, expected_stream, expected_domain, msg_id, payload)?;
        self.wait_ack(ticket).await
    }

    /// Convenience helper combining [`Self::enqueue_with_headers`] and [`Self::wait_ack`].
    pub async fn publish_with_headers(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
    ) -> Result<ConfirmedAck, PublishError> {
        let ticket = self.enqueue_with_headers(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            extra_headers,
            payload,
        )?;
        self.wait_ack(ticket).await
    }

    /// Convenience helper combining [`Self::enqueue_slice`] and [`Self::wait_ack`].
    pub async fn publish_slice(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        payload: &[u8],
    ) -> Result<ConfirmedAck, PublishError> {
        let ticket =
            self.enqueue_slice(subject, expected_stream, expected_domain, msg_id, payload)?;
        self.wait_ack(ticket).await
    }

    /// Convenience helper combining [`Self::enqueue_slice_with_headers`] and [`Self::wait_ack`].
    pub async fn publish_slice_with_headers(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: &[u8],
    ) -> Result<ConfirmedAck, PublishError> {
        let ticket = self.enqueue_slice_with_headers(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            extra_headers,
            payload,
        )?;
        self.wait_ack(ticket).await
    }

    /// Frees the matching ticket's slot and wakes its registered waiter, which
    /// receives [`PublishError::UnexpectedAck`] on its next poll. Cancellation
    /// leaves queued writes intact, so the broker may still store the message.
    pub fn cancel(&self, ticket: PublishTicket) {
        self.inner.borrow_mut().cancel(ticket);
    }
}

struct CancelGuard<'a> {
    publisher: &'a Publisher,
    ticket: PublishTicket,
    active: bool,
}

impl Drop for CancelGuard<'_> {
    fn drop(&mut self) {
        if self.active {
            self.publisher.cancel(self.ticket);
        }
    }
}

struct CapacityWaiterGuard<'a> {
    publisher: &'a Publisher,
    waiter_id: usize,
}

impl Drop for CapacityWaiterGuard<'_> {
    fn drop(&mut self) {
        self.publisher
            .inner
            .borrow_mut()
            .unregister_capacity_waiter(self.waiter_id);
    }
}

struct IdleOwnerGuard<'a> {
    publisher: &'a Publisher,
}

impl Drop for IdleOwnerGuard<'_> {
    fn drop(&mut self) {
        self.publisher.release_idle();
    }
}

#[cfg(test)]
mod tests {
    use super::AuthConfig;
    use crate::tls::TlsConfig;

    #[test]
    fn debug_redacts_auth_and_tls_secrets() {
        let creds_dbg = format!(
            "{:?}",
            AuthConfig::Creds {
                jwt: "secret-jwt-payload".into(),
                seed: "SUASECRETSEEDVALUE".into(),
            }
        );
        assert!(!creds_dbg.contains("secret-jwt-payload"));
        assert!(!creds_dbg.contains("SUASECRETSEEDVALUE"));
        assert!(creds_dbg.contains("[REDACTED"));

        let tls_dbg = format!(
            "{:?}",
            TlsConfig {
                ca_pem: b"-----BEGIN CERTIFICATE-----ca-----END CERTIFICATE-----".to_vec(),
                client_cert_pem: Some(b"client-cert-bytes".to_vec()),
                client_key_pem: Some(b"PRIVATE-KEY-SECRET-MATERIAL".to_vec()),
                tls_first: false,
                client_config: None,
            }
        );
        assert!(!tls_dbg.contains("PRIVATE-KEY-SECRET-MATERIAL"));
        assert!(!tls_dbg.contains("client-cert-bytes"));
        assert!(tls_dbg.contains("[REDACTED"));
    }
}
