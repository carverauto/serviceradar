// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Socket flush, vectored write advancement, and server frame read loop.

use std::{
    io::IoSlice,
    pin::Pin,
    task::{Context, Poll},
};

use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

use super::{
    PublishError,
    engine::{PendingWrite, PublisherInner},
    handshake::Stream,
    reply::resolve_reply,
};
use crate::protocol::{self, ServerFrame};

const MAX_IOV_SLICES: usize = 16;

impl PublisherInner {
    fn queue_pending_pongs(&mut self) {
        while self.pending_pongs > 0 {
            let free = self.write_buf.len() - (self.write_end - self.write_start);
            if free < 6 {
                break;
            }
            if self.write_buf.len() - self.write_end < 6 {
                self.compact_write_buf();
            }
            self.write_buf[self.write_end..self.write_end + 6].copy_from_slice(b"PONG\r\n");
            self.write_end += 6;
            if !self.pending_writes.is_empty() {
                self.push_inline_entry(6);
            }
            self.pending_pongs -= 1;
        }
    }

    pub(super) fn poll_io(&mut self, cx: &mut Context<'_>) {
        if self.stream.is_none() {
            return;
        }
        self.flush_writes(cx);
        if self.stream.is_none() {
            return;
        }
        self.read_frames(cx);
        if self.stream.is_some() && self.pending_pongs > 0 {
            self.flush_writes(cx);
        }
    }

    fn flush_writes(&mut self, cx: &mut Context<'_>) {
        loop {
            self.queue_pending_pongs();
            if self.pending_writes.is_empty() {
                if self.write_start == self.write_end {
                    self.write_start = 0;
                    self.write_end = 0;
                    if !self.needs_flush {
                        return;
                    }
                    let Some(stream) = self.stream.as_mut() else {
                        return;
                    };
                    match Pin::new(stream).poll_flush(cx) {
                        Poll::Ready(Ok(())) => {
                            self.needs_flush = false;
                            return;
                        }
                        Poll::Ready(Err(e)) => {
                            self.disconnect_io(e);
                            return;
                        }
                        Poll::Pending => return,
                    }
                }
                let Some(stream) = self.stream.as_mut() else {
                    return;
                };
                let is_tls = matches!(stream, Stream::Tls(_));
                match Pin::new(stream)
                    .poll_write(cx, &self.write_buf[self.write_start..self.write_end])
                {
                    Poll::Ready(Ok(0)) => {
                        self.disconnect_with(|| PublishError::Disconnected);
                        return;
                    }
                    Poll::Ready(Ok(n)) => {
                        self.write_start += n;
                        if is_tls {
                            self.needs_flush = true;
                        }
                        self.wake_ready_capacity_waiters();
                    }
                    Poll::Ready(Err(e)) => {
                        self.disconnect_io(e);
                        return;
                    }
                    Poll::Pending => return,
                }
            } else {
                let mut slices = [IoSlice::new(&[]); MAX_IOV_SLICES];
                let mut count = 0usize;
                let mut buf_cursor = self.write_start;
                for entry in &self.pending_writes {
                    if count == MAX_IOV_SLICES {
                        break;
                    }
                    slices[count] = match entry {
                        PendingWrite::Inline(len) => {
                            let s = &self.write_buf[buf_cursor..buf_cursor + *len];
                            buf_cursor += *len;
                            IoSlice::new(s)
                        }
                        PendingWrite::Payload { data, offset } => IoSlice::new(&data[*offset..]),
                        PendingWrite::Crlf(offset) => {
                            IoSlice::new(&b"\r\n"[usize::from(*offset)..])
                        }
                    };
                    count += 1;
                }
                let Some(stream) = self.stream.as_mut() else {
                    return;
                };
                let is_tls = matches!(stream, Stream::Tls(_));
                let prev_write_start = self.write_start;
                let prev_pending_len = self.pending_writes.len();
                match Pin::new(stream).poll_write_vectored(cx, &slices[..count]) {
                    Poll::Ready(Ok(0)) => {
                        self.disconnect_with(|| PublishError::Disconnected);
                        return;
                    }
                    Poll::Ready(Ok(mut n)) => {
                        self.advance_pending_writes(&mut n);
                        if is_tls {
                            self.needs_flush = true;
                        }
                        if self.write_start > prev_write_start
                            || self.pending_writes.len() < prev_pending_len
                        {
                            self.wake_ready_capacity_waiters();
                        }
                    }
                    Poll::Ready(Err(e)) => {
                        self.disconnect_io(e);
                        return;
                    }
                    Poll::Pending => return,
                }
            }
        }
    }

    fn advance_pending_writes(&mut self, n: &mut usize) {
        while *n > 0 {
            let Some(front) = self.pending_writes.front_mut() else {
                break;
            };
            match front {
                PendingWrite::Inline(len) => {
                    let take = (*n).min(*len);
                    self.write_start += take;
                    *len -= take;
                    *n -= take;
                    if *len == 0 {
                        self.pending_writes.pop_front();
                    }
                }
                PendingWrite::Payload { data, offset } => {
                    let take = (*n).min(data.len() - *offset);
                    *offset += take;
                    *n -= take;
                    if *offset == data.len() {
                        self.pending_writes.pop_front();
                    }
                }
                PendingWrite::Crlf(offset) => {
                    let take = (*n).min(2 - usize::from(*offset));
                    *offset += take as u8;
                    *n -= take;
                    if *offset == 2 {
                        self.pending_writes.pop_front();
                    }
                }
            }
        }
    }

    fn read_frames(&mut self, cx: &mut Context<'_>) {
        loop {
            loop {
                let (frame, consumed) =
                    match protocol::parse_frame(&self.read_buf[self.read_start..self.read_end]) {
                        Ok(Some(pair)) => pair,
                        Ok(None) => break,
                        Err(_) => {
                            self.disconnect_with(|| {
                                PublishError::Protocol("malformed server frame")
                            });
                            return;
                        }
                    };
                match frame {
                    ServerFrame::Ping => self.pending_pongs = self.pending_pongs.saturating_add(1),
                    ServerFrame::Pong | ServerFrame::Ok | ServerFrame::Info(_) => {}
                    ServerFrame::Err(_) => {
                        self.disconnect_with(|| {
                            PublishError::Protocol("server reported protocol error")
                        });
                        return;
                    }
                    ServerFrame::Msg {
                        subject, payload, ..
                    } => resolve_reply(
                        &mut self.slots,
                        &self.inbox_prefix[..self.inbox_prefix_len],
                        subject,
                        None,
                        payload,
                    ),
                    ServerFrame::HMsg {
                        subject,
                        payload,
                        status,
                        ..
                    } => resolve_reply(
                        &mut self.slots,
                        &self.inbox_prefix[..self.inbox_prefix_len],
                        subject,
                        status,
                        payload,
                    ),
                }
                self.read_start += consumed;
                if self.read_start == self.read_end {
                    self.read_start = 0;
                    self.read_end = 0;
                    break;
                }
            }

            if self.read_end == self.read_buf.len() {
                if self.read_start == 0 {
                    self.disconnect_with(|| {
                        PublishError::Protocol("incoming frame exceeds read buffer")
                    });
                    return;
                }
                self.read_buf.copy_within(self.read_start..self.read_end, 0);
                self.read_end -= self.read_start;
                self.read_start = 0;
            }

            let Some(stream) = self.stream.as_mut() else {
                return;
            };
            let mut rbuf = ReadBuf::new(&mut self.read_buf[self.read_end..]);
            match Pin::new(stream).poll_read(cx, &mut rbuf) {
                Poll::Ready(Ok(())) => {
                    let n = rbuf.filled().len();
                    if n == 0 {
                        self.disconnect_with(|| PublishError::Disconnected);
                        return;
                    }
                    self.read_end += n;
                }
                Poll::Ready(Err(e)) => {
                    self.disconnect_io(e);
                    return;
                }
                Poll::Pending => return,
            }
        }
    }
}
