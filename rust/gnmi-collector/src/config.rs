// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Subscription profile, timeouts, events, and OpenConfig SubscribeRequest builder.

use std::{
    collections::VecDeque,
    pin::Pin,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::Result;
use bytes::{Bytes, BytesMut};
use jetstream_push::{INLINE_PAYLOAD_LIMIT, PublishTicket, Publisher};
use tokio::time::Sleep;

use crate::{
    batch::BatchConfig,
    gnmi,
    projection::{self, Leaf},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeafSelection {
    InOctetsOnly,
    StandardInterface,
}

impl LeafSelection {
    #[inline]
    pub(crate) fn active_mask(self) -> [bool; 3] {
        match self {
            Self::InOctetsOnly => [true, false, false],
            Self::StandardInterface => [true, true, true],
        }
    }

    #[inline]
    pub(crate) fn allows(self, leaf: Leaf) -> bool {
        match self {
            Self::InOctetsOnly => leaf == Leaf::InOctets,
            Self::StandardInterface => true,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Profile {
    pub leaves: LeafSelection,
    pub batch: BatchConfig,
    pub max_in_flight: usize,
    pub stream_window_bytes: u32,
    pub connection_window_bytes: u32,
}

impl Profile {
    pub fn in_octets_only() -> Self {
        Self::default()
    }

    pub fn standard_interface() -> Self {
        Self {
            leaves: LeafSelection::StandardInterface,
            ..Self::default()
        }
    }
}

impl Default for Profile {
    fn default() -> Self {
        Self {
            leaves: LeafSelection::InOctetsOnly,
            batch: BatchConfig::default(),
            max_in_flight: 1,
            stream_window_bytes: 256 * 1024,
            connection_window_bytes: 1024 * 1024,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SessionConfig {
    pub profile: Profile,
    pub connect_timeout: Duration,
    pub setup_timeout: Duration,
}

impl Default for SessionConfig {
    fn default() -> Self {
        Self {
            profile: Profile::default(),
            connect_timeout: Duration::from_secs(5),
            setup_timeout: Duration::from_secs(10),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Event {
    Synchronized,
    Stored {
        sequence: u64,
        points: usize,
    },
    Gap {
        dropped_points: usize,
        reason: &'static str,
    },
}

fn sub_path(leaf_name: &str) -> gnmi::Path {
    let mut names = vec!["interfaces", "interface", "state"];
    if leaf_name != "mtu" {
        names.push("counters");
    }
    names.push(leaf_name);
    let mut elem: Vec<_> = names
        .into_iter()
        .map(|name| gnmi::PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), "*".into());
    gnmi::Path {
        origin: "openconfig".into(),
        elem,
        ..Default::default()
    }
}

pub(crate) fn build_request(interval_ns: u64, leaves: LeafSelection) -> gnmi::SubscribeRequest {
    let paths: &[&str] = match leaves {
        LeafSelection::InOctetsOnly => &["in-octets"],
        LeafSelection::StandardInterface => &["in-octets", "out-octets", "mtu"],
    };
    let subscription = paths
        .iter()
        .map(|leaf| gnmi::Subscription {
            path: Some(sub_path(leaf)),
            mode: gnmi::SubscriptionMode::Sample as i32,
            sample_interval: interval_ns,
            ..Default::default()
        })
        .collect();
    let list = gnmi::SubscriptionList {
        subscription,
        encoding: gnmi::Encoding::Proto as i32,
        mode: gnmi::subscription_list::Mode::Stream as i32,
        ..Default::default()
    };
    gnmi::SubscribeRequest {
        request: Some(gnmi::subscribe_request::Request::Subscribe(list)),
        ..Default::default()
    }
}

pub(crate) fn init_buf_pool(buf_cap: usize, max_in_flight: usize) -> Vec<BytesMut> {
    if buf_cap <= INLINE_PAYLOAD_LIMIT {
        return Vec::new();
    }
    let pool_len = max_in_flight + 1;
    let mut pool = Vec::with_capacity(pool_len);
    for _ in 0..pool_len {
        // Pre-promote KIND_VEC -> KIND_ARC once so large-batch freeze/try_into_mut stays zero-alloc.
        let promoted = BytesMut::with_capacity(buf_cap)
            .freeze()
            .try_into_mut()
            .unwrap_or_else(|_| BytesMut::with_capacity(buf_cap));
        pool.push(promoted);
    }
    pool
}

#[inline]
pub(crate) fn sync_sleep(
    sleep: Pin<&mut Sleep>,
    armed_at: &mut Option<Instant>,
    next: Option<Instant>,
) {
    match next {
        Some(dl) if *armed_at != Some(dl) => {
            sleep.reset(dl.into());
            *armed_at = Some(dl);
        }
        None => *armed_at = None,
        _ => {}
    }
}

#[inline]
pub(crate) fn unix_nanos() -> Result<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_nanos()
        .try_into()?)
}

pub(crate) struct PendingBatch {
    pub(crate) ticket: PublishTicket,
    pub(crate) points: usize,
    pub(crate) body: Option<Bytes>,
    pub(crate) enqueued_at: Instant,
}

// Cancels all in-flight tickets and bumps generation if `step` is dropped/cancelled
// or exits with an error. Disarmed on normal `Ok` return.
pub(crate) struct FailGuard<'a> {
    pub(crate) pending: &'a mut VecDeque<PendingBatch>,
    pub(crate) inline_buf: &'a mut BytesMut,
    pub(crate) buf_pool: &'a mut Vec<BytesMut>,
    pub(crate) buf_cap: usize,
    pub(crate) publisher: &'a Publisher,
    pub(crate) generation: &'a mut u64,
    pub(crate) armed: bool,
}

impl FailGuard<'_> {
    pub(crate) async fn wait_oldest(&mut self) -> Result<Event> {
        let item = self.pending.pop_front().expect("checked non-empty");
        let ack = self
            .publisher
            .wait_ack(item.ticket)
            .await
            .map_err(anyhow::Error::msg)?;
        recycle_buffer(self.buf_pool, item.body, self.buf_cap);
        Ok(Event::Stored {
            sequence: ack.sequence,
            points: item.points,
        })
    }
}

impl Drop for FailGuard<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        while let Some(item) = self.pending.pop_front() {
            self.publisher.cancel(item.ticket);
            recycle_buffer(self.buf_pool, item.body, self.buf_cap);
        }
        *self.generation = self.generation.wrapping_add(1);
    }
}

#[inline]
pub(crate) fn recycle_buffer(pool: &mut Vec<BytesMut>, body: Option<Bytes>, cap: usize) {
    let Some(body) = body else { return };
    let mut buf = body
        .try_into_mut()
        .unwrap_or_else(|_| BytesMut::with_capacity(cap));
    buf.clear();
    if pool.len() < pool.capacity() {
        pool.push(buf);
    }
}

pub(crate) fn count_samples(frame: &[u8]) -> usize {
    let mut n = 0usize;
    let _ = projection::visit(frame, &mut |_| {
        n += 1;
        Ok(())
    });
    n
}
