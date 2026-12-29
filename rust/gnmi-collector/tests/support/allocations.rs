// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Count Rust heap requests on the current worker, excluding other tests and peers.

use std::{
    alloc::{GlobalAlloc, Layout, System},
    cell::Cell,
};

thread_local! {
    static REQUESTS: Cell<u64> = const { Cell::new(0) };
    static DEALLOCS: Cell<u64> = const { Cell::new(0) };
    static BYTES_ALLOCATED: Cell<usize> = const { Cell::new(0) };
}

pub fn count() -> u64 {
    REQUESTS.get()
}

pub fn dealloc_count() -> u64 {
    DEALLOCS.get()
}

pub fn bytes_allocated() -> usize {
    BYTES_ALLOCATED.get()
}

fn record(size: usize) {
    // Allocator callbacks cannot unwind, even during thread teardown.
    let _ = REQUESTS.try_with(|n| n.set(n.get().wrapping_add(1)));
    let _ = BYTES_ALLOCATED.try_with(|b| b.set(b.get().wrapping_add(size)));
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

struct Counting;

// SAFETY: All operations delegate unchanged to System. Recording uses only
// const-initialized, destructor-free thread local storage and never allocates.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record(layout.size());
        // SAFETY: The caller supplies a valid nonzero allocation layout.
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record(layout.size());
        // SAFETY: Same layout contract as alloc, with zeroing provided by System.
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        record(size);
        // SAFETY: System owns the original block and the caller supplies a valid size.
        unsafe { System.realloc(ptr, layout, size) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        let _ = DEALLOCS.try_with(|n| n.set(n.get().wrapping_add(1)));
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

#[test]
fn warmed_multi_update_visit_and_48_point_batch_need_no_heap_allocations() {
    use bytes::BytesMut;
    use jetstream_push::IngressIdGenerator;
    use prost::Message;
    use serviceradar_gnmi_collector::{
        batch::{BatchBuilder, BatchConfig, Route},
        gnmi::SubscribeResponse,
        projection::visit,
    };
    use serviceradar_metric_proto::MetricBatch;
    use std::{hint::black_box, time::Duration};

    let frame = SubscribeResponse {
        response: Some(super::peer::multi_update(48, true)),
        ..Default::default()
    }
    .encode_to_vec();
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    let cfg = BatchConfig {
        max_points: 64,
        max_bytes: 32 * 1024,
        max_age: Duration::from_millis(100),
    };
    let mut builder = BatchBuilder::new(&route, cfg);
    let mut out = BytesMut::with_capacity(cfg.max_bytes);
    let mut id_gen = IngressIdGenerator::from_seed([1, 2, 3, 4, 5, 6, 7, 8]);
    let mut id_buf = [0u8; 32];

    // Warm once.
    visit(black_box(&frame), &mut |sample| {
        builder
            .push(sample, sample.timestamp_ns + 1)
            .map_err(|_| "push failed")
    })
    .unwrap();
    let msg_id = id_gen.next_into(&mut id_buf);
    builder
        .finish(&route, msg_id, 1_700_000_000_000_000_010, &mut out)
        .unwrap();

    // Steady-state loop MUST perform zero Rust heap allocations.
    let before = count();
    for _ in 0..32 {
        visit(black_box(&frame), &mut |sample| {
            builder
                .push(sample, sample.timestamp_ns + 1)
                .map_err(|_| "push failed")
        })
        .unwrap();
        let msg_id = id_gen.next_into(&mut id_buf);
        let n = builder
            .finish(&route, msg_id, 1_700_000_000_000_000_010, &mut out)
            .unwrap();
        assert_eq!(n, 48);
        black_box(&out[..]);
    }
    assert_eq!(count(), before);

    let batch = MetricBatch::decode(&out[..]).unwrap();
    let total_points: usize = batch.metrics.iter().map(|m| m.points.len()).sum();
    assert_eq!(total_points, 48);
    assert_eq!(batch.metrics.len(), 3);
}

#[test]
fn warmed_compiled_ai_fabric_and_optics_need_no_heap_allocations() {
    use bytes::BytesMut;
    use jetstream_push::IngressIdGenerator;
    use prost::Message;
    use serviceradar_gnmi_collector::{
        CompiledProfile, ProfilePreset,
        batch::{BatchBuilder, BatchConfig, Route},
        gnmi::{
            Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
            subscribe_response::Response as Body, typed_value::Value,
        },
        projection::visit_compiled,
    };
    use serviceradar_metric_proto::MetricBatch;
    use std::{hint::black_box, time::Duration};

    let make_path = |elems: &[(&str, &[(&str, &str)])]| GnmiPath {
        origin: "openconfig".into(),
        elem: elems
            .iter()
            .map(|(n, ks)| PathElem {
                name: (*n).into(),
                key: ks.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect(),
            })
            .collect(),
        ..Default::default()
    };
    let frame = SubscribeResponse {
        response: Some(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_000,
            atomic: true,
            update: vec![
                Update {
                    path: Some(make_path(&[
                        ("qos", &[]),
                        ("interfaces", &[]),
                        ("interface", &[("interface-id", "Ethernet1/1")]),
                        ("output", &[]),
                        ("queues", &[]),
                        ("queue", &[("name", "3")]),
                        ("state", &[]),
                        ("ecn-marked-pkts", &[]),
                    ])),
                    val: Some(TypedValue {
                        value: Some(Value::UintVal(999)),
                    }),
                    ..Default::default()
                },
                Update {
                    path: Some(make_path(&[
                        ("components", &[]),
                        ("component", &[("name", "Ethernet1/1")]),
                        ("transceiver", &[]),
                        ("physical-channels", &[]),
                        ("channel", &[("index", "1")]),
                        ("state", &[]),
                        ("output-power", &[]),
                        ("instant", &[]),
                    ])),
                    val: Some(TypedValue {
                        value: Some(Value::DoubleVal(-2.25)),
                    }),
                    ..Default::default()
                },
            ],
            ..Default::default()
        })),
        ..Default::default()
    }
    .encode_to_vec();

    let compiled =
        CompiledProfile::from_preset(ProfilePreset::AiFabricFull, Duration::from_secs(10)).unwrap();
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    let cfg = BatchConfig {
        max_points: 16,
        max_bytes: 16 * 1024,
        max_age: Duration::from_millis(100),
    };
    let mut builder = BatchBuilder::for_compiled_profile(&route, cfg, compiled.active_mask);
    let mut out = BytesMut::with_capacity(cfg.max_bytes);
    let mut id_gen = IngressIdGenerator::from_seed([9, 8, 7, 6, 5, 4, 3, 2]);
    let mut id_buf = [0u8; 32];

    // Warm once.
    visit_compiled(
        black_box(&frame),
        &compiled,
        &mut |sample| {
            builder
                .push_mapped(&sample, sample.timestamp_ns + 1)
                .map_err(|_| "push failed")
        },
        &mut |_| Ok(()),
    )
    .unwrap();
    let msg_id = id_gen.next_into(&mut id_buf);
    builder
        .finish(&route, msg_id, 1_800_000_000_000_000_010, &mut out)
        .unwrap();

    let before = count();
    for _ in 0..32 {
        visit_compiled(
            black_box(&frame),
            &compiled,
            &mut |sample| {
                builder
                    .push_mapped(&sample, sample.timestamp_ns + 1)
                    .map_err(|_| "push failed")
            },
            &mut |_| Ok(()),
        )
        .unwrap();
        let msg_id = id_gen.next_into(&mut id_buf);
        let n = builder
            .finish(&route, msg_id, 1_800_000_000_000_000_010, &mut out)
            .unwrap();
        assert_eq!(n, 2);
        black_box(&out[..]);
    }
    assert_eq!(count(), before);

    let batch = MetricBatch::decode(&out[..]).unwrap();
    assert_eq!(batch.metrics.len(), 2);
}

#[test]
fn ai_fabric_full_batch_builder_ram_is_bounded_to_max_bytes() {
    use serviceradar_gnmi_collector::{
        CompiledProfile, ProfilePreset,
        batch::{BatchBuilder, BatchConfig, Route},
    };
    use std::time::Duration;

    let compiled =
        CompiledProfile::from_preset(ProfilePreset::AiFabricFull, Duration::from_secs(10)).unwrap();
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    let cfg = BatchConfig {
        max_points: 256,
        max_bytes: 256 * 1024,
        max_age: Duration::from_millis(100),
    };
    let before = bytes_allocated();
    let builder = BatchBuilder::for_compiled_profile(&route, cfg, compiled.active_mask);
    let used = bytes_allocated().saturating_sub(before);
    drop(builder);
    assert!(
        used <= cfg.max_bytes + 16 * 1024,
        "AiFabricFull BatchBuilder allocated {used} bytes (expected <= {})",
        cfg.max_bytes + 16 * 1024
    );
}

#[test]
fn promoted_buffer_freeze_recycle_performs_zero_allocs_and_frees() {
    use bytes::BufMut;
    use serviceradar_gnmi_collector::config::alloc_promoted_buf;

    let mut buf = alloc_promoted_buf(4096);
    let before_allocs = count();
    let before_deallocs = dealloc_count();
    for i in 0..100u8 {
        buf.put_slice(&[i; 128]);
        let frozen = buf.freeze();
        assert_eq!(frozen.len(), 128);
        buf = frozen
            .try_into_mut()
            .expect("promoted buffer must stay uniquely owned");
        buf.clear();
    }
    assert_eq!(
        count(),
        before_allocs,
        "freeze -> try_into_mut cycle allocated heap memory"
    );
    assert_eq!(
        dealloc_count(),
        before_deallocs,
        "freeze -> try_into_mut cycle freed heap memory"
    );
}
