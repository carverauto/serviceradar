// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Count Rust heap requests on the current worker, excluding other tests and peers.

use std::{
    alloc::{GlobalAlloc, Layout, System},
    cell::Cell,
};

thread_local! {
    static REQUESTS: Cell<u64> = const { Cell::new(0) };
}

pub fn count() -> u64 {
    REQUESTS.get()
}

fn record() {
    // Allocator callbacks cannot unwind, even during thread teardown.
    let _ = REQUESTS.try_with(|n| n.set(n.get().wrapping_add(1)));
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

struct Counting;

// SAFETY: All operations delegate unchanged to System. Recording uses only
// const-initialized, destructor-free thread local storage and never allocates.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record();
        // SAFETY: The caller supplies a valid nonzero allocation layout.
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record();
        // SAFETY: Same layout contract as alloc, with zeroing provided by System.
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        record();
        // SAFETY: System owns the original block and the caller supplies a valid size.
        unsafe { System.realloc(ptr, layout, size) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: System allocated the block with this layout.
        unsafe { System.dealloc(ptr, layout) }
    }
}

#[test]
fn warmed_projection_and_batch_encoding_need_no_heap_allocations() {
    use bytes::BytesMut;
    use prost::Message;
    use serviceradar_gnmi_collector::{
        batch::Route,
        gnmi::SubscribeResponse,
        projection::{Response, parse},
    };
    use serviceradar_metric_proto::MetricBatch;
    use std::hint::black_box;

    let frames = [0, 2].map(|index| {
        SubscribeResponse {
            response: Some(super::peer::update(index)),
            ..Default::default()
        }
        .encode_to_vec()
    });
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    let baseline = count();
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
    assert!(count() > baseline, "counter missed the output allocation");

    let project = |frame: &[u8], out: &mut BytesMut| {
        let Response::Sample(sample) = parse(black_box(frame)).unwrap() else {
            panic!("expected an interface sample")
        };
        let now = sample.timestamp_ns + 1;
        route.encode(sample, "batch-1", now, now, out).unwrap();
        black_box(&out[..]);
    };
    project(&frames[0], &mut out);
    let before = count();
    for frame in frames.iter().cycle().take(64) {
        project(frame, &mut out);
    }
    assert_eq!(count(), before);
    let batch = MetricBatch::decode(&out[..]).unwrap();
    assert_eq!(batch.metrics[0].points[0].raw_value, "9007199254740995");
}
