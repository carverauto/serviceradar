// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use crate::OwnershipShard;
use crate::types::{
    AddrKey, EndpointKey, ExactPeerKey, LeaseOp, LookupKey, LookupOutcome, OwnerExecOwnership,
    OwnerInput, RelaxedPeerKey, RemoteEndpoint, ShardConfig,
};
use crate::wire::{EventKey, WireError, WireEvent, decode_header, encode_batch};

fn ip6(last: u8) -> [u8; 16] {
    [
        0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last,
    ]
}

fn owner<'a>(
    agent_id: &'a [u8],
    pid: u64,
    container_id: &'a [u8],
    workload_identity: &'a [u8],
) -> OwnerInput<'a> {
    OwnerInput {
        agent_id,
        pid,
        uid: 1000,
        comm: b"synthetic-svc",
        cmdline: b"synthetic-svc --role=test",
        container_id,
        workload_identity,
        exec_ownership: Some(OwnerExecOwnership {
            state: 1,
            package_name: b"synthetic-pkg",
            installed_version: b"1.0.0",
            executable_path: b"/usr/bin/synthetic-svc",
        }),
    }
}

#[test]
fn wire_round_trip_and_rejects_malformed_inputs() {
    let mut buf = Vec::new();
    let owners = [owner(b"agent-a", 10, b"ctr-1", b"wl-1")];
    let events = [
        WireEvent {
            op: LeaseOp::Open,
            closed: false,
            connected: true,
            key: EventKey::Endpoint(EndpointKey::new(1, 6, ip6(1), 40001)),
            owner_idx: 0,
            lease_id: 1,
            first_seen: 100,
            last_seen: 100,
            ttl_seconds: 3600,
            remote: Some(RemoteEndpoint {
                ip: ip6(9),
                port: 443,
            }),
        },
        WireEvent {
            op: LeaseOp::Open,
            closed: false,
            connected: false,
            key: EventKey::ExactPeer(ExactPeerKey::new(1, 6, ip6(2), 8080, ip6(8), 51000)),
            owner_idx: 0,
            lease_id: 2,
            first_seen: 100,
            last_seen: 100,
            ttl_seconds: 3600,
            remote: None,
        },
        WireEvent {
            op: LeaseOp::Open,
            closed: false,
            connected: false,
            key: EventKey::RelaxedPeer(RelaxedPeerKey::new(1, 17, ip6(3), ip6(7), 53)),
            owner_idx: 0,
            lease_id: 3,
            first_seen: 100,
            last_seen: 100,
            ttl_seconds: 3600,
            remote: None,
        },
        WireEvent {
            op: LeaseOp::AddrOpen,
            closed: false,
            connected: false,
            key: EventKey::Address(AddrKey::new(1, ip6(4))),
            owner_idx: 0,
            lease_id: 4,
            first_seen: 100,
            last_seen: 100,
            ttl_seconds: 3600,
            remote: None,
        },
    ];
    encode_batch(&mut buf, 42, true, &owners, &events).unwrap();
    let header = decode_header(&buf).unwrap();
    assert_eq!(header.batch_seq, 42);
    assert!(header.snapshot_complete());
    assert_eq!(header.owner_count, 1);
    assert_eq!(header.event_count, 4);

    let mut shard = OwnershipShard::new(ShardConfig::default());
    let summary = shard.apply_wire_batch(&buf).unwrap();
    assert_eq!(summary.event_count, 4);
    assert_eq!(shard.key_count(), 3);
    assert!(shard.is_address_monitored(1, ip6(4)));

    // Malformed frames are rejected before any state changes: a fresh shard
    // stays empty, with no interned owners, keys, presence or allocations.
    let mut extra = buf.clone();
    extra.push(0);
    let mut bad_magic = buf.clone();
    bad_magic[0] = b'X';
    for malformed in [&buf[..buf.len() - 1], &extra[..], &bad_magic[..]] {
        let mut fresh = OwnershipShard::new(ShardConfig::default());
        let before = fresh.memory_stats();
        assert!(fresh.apply_wire_batch(malformed).is_err());
        assert_eq!(fresh.key_count(), 0);
        assert_eq!(fresh.owner_count(), 0);
        assert_eq!(fresh.interval_count(), 0);
        assert!(!fresh.is_address_monitored(1, ip6(4)));
        assert_eq!(fresh.memory_stats(), before);
        assert_eq!(fresh.stats().applied_events, 0);
    }

    // Overlong cmdline rejected (> 256 bytes).
    let long_cmd = vec![b'x'; 257];
    let bad_owner = [OwnerInput {
        cmdline: &long_cmd,
        ..owners[0]
    }];
    let mut tmp = Vec::new();
    assert_eq!(
        encode_batch(&mut tmp, 1, false, &bad_owner, &events[..1]),
        Err(WireError::CmdlineTooLong(257))
    );
}

#[test]
fn history_cap_evicts_beyond_horizon_first_and_counts_in_horizon() {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 900,
        history_cap: 4,
        prune_before: Some(-900),
        ..ShardConfig::default()
    });
    let key = EndpointKey::new(1, 6, ip6(10), 40003);

    for i in 0..4u64 {
        let o = owner(b"agent-a", i + 1, b"ctr", b"wl");
        let first = -800 + (i as i64) * 50;
        let ev = WireEvent {
            op: LeaseOp::Open,
            closed: true,
            connected: true,
            key: EventKey::Endpoint(key),
            owner_idx: 0,
            lease_id: i + 1,
            first_seen: first,
            last_seen: first + 40,
            ttl_seconds: 3600,
            remote: None,
        };
        assert!(shard.apply_event(&o, &ev).unwrap());
    }
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(key)), 4);
    assert_eq!(shard.stats().history_evicted, 0);

    // A 5th lease forces eviction of the oldest in-horizon interval.
    let o5 = owner(b"agent-a", 5, b"ctr", b"wl");
    let ev5 = WireEvent {
        op: LeaseOp::Open,
        closed: false,
        connected: true,
        key: EventKey::Endpoint(key),
        owner_idx: 0,
        lease_id: 5,
        first_seen: -500,
        last_seen: -490,
        ttl_seconds: 3600,
        remote: None,
    };
    assert!(shard.apply_event(&o5, &ev5).unwrap());
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(key)), 4);
    assert_eq!(shard.stats().history_evicted, 1);
    assert_eq!(
        shard.lookup_with_skew(&LookupKey::Endpoint(key), -780, 0),
        LookupOutcome::NotFound
    );
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(key), -730, 0),
        LookupOutcome::Found { .. }
    ));
}

#[test]
fn deterministic_tie_break_skew_and_full_tuple_ambiguity() {
    let mut shard = OwnershipShard::new(ShardConfig {
        skew_secs: 5,
        late_cutoff_secs: Some(150),
        ..ShardConfig::default()
    });
    let key = EndpointKey::new(1, 6, ip6(20), 443);

    // Host-only older lease on agent-b.
    let o_b = owner(b"agent-b", 10, b"", b"");
    shard
        .apply_event(
            &o_b,
            &WireEvent {
                op: LeaseOp::Open,
                closed: false,
                connected: false,
                key: EventKey::Endpoint(key),
                owner_idx: 0,
                lease_id: 1,
                first_seen: 100,
                last_seen: 100,
                ttl_seconds: 600,
                remote: None,
            },
        )
        .unwrap();

    // Container-scoped newer lease on agent-a beats host-only and triggers late conflict.
    let o_a = owner(b"agent-a", 20, b"ctr-a", b"wl-a");
    shard
        .apply_event(
            &o_a,
            &WireEvent {
                op: LeaseOp::Open,
                closed: false,
                connected: false,
                key: EventKey::Endpoint(key),
                owner_idx: 0,
                lease_id: 2,
                first_seen: 105,
                last_seen: 105,
                ttl_seconds: 600,
                remote: None,
            },
        )
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 1);

    // Skew tolerance matches 5s before first_seen.
    assert!(matches!(
        shard.lookup(&LookupKey::Endpoint(key), 96),
        LookupOutcome::Found {
            ambiguous: false,
            ..
        }
    ));

    // At 120 both overlap; container-scoped agent-a wins and is marked ambiguous.
    match shard.lookup(&LookupKey::Endpoint(key), 120) {
        LookupOutcome::Found {
            owner_id,
            ambiguous,
            competing_owners,
            ..
        } => {
            assert!(ambiguous);
            assert_eq!(competing_owners, 1);
            assert_eq!(shard.owner(owner_id).unwrap().agent_id, b"agent-a");
        }
        other => panic!("unexpected lookup outcome: {other:?}"),
    }
    assert_eq!(shard.stats().ambiguous_lookups, 1);

    // Distinct owner with identical (has_container, first_seen, agent_id, pid) produces AmbiguousTie.
    let o_a_dup = OwnerInput {
        comm: b"synthetic-alt",
        ..o_a
    };
    shard
        .apply_event(
            &o_a_dup,
            &WireEvent {
                op: LeaseOp::Open,
                closed: false,
                connected: false,
                key: EventKey::Endpoint(key),
                owner_idx: 0,
                lease_id: 3,
                first_seen: 105,
                last_seen: 105,
                ttl_seconds: 600,
                remote: None,
            },
        )
        .unwrap();
    assert!(matches!(
        shard.lookup(&LookupKey::Endpoint(key), 120),
        LookupOutcome::AmbiguousTie {
            competing_owners: 2
        }
    ));
}

#[test]
fn expiry_wheel_and_snapshot_omission_closure() {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 900,
        skew_secs: 0,
        prune_before: Some(-10_000),
        ..ShardConfig::default()
    });
    let k_seen = EndpointKey::new(1, 6, ip6(30), 80);
    let k_omitted = EndpointKey::new(1, 6, ip6(30), 81);
    let k_future = EndpointKey::new(1, 6, ip6(30), 82);
    let o = owner(b"agent-snap", 7, b"ctr", b"wl");

    for (id, k, first) in [(1, k_seen, 100), (2, k_omitted, 100), (3, k_future, 250)] {
        shard
            .apply_event(
                &o,
                &WireEvent {
                    op: LeaseOp::Open,
                    closed: false,
                    connected: false,
                    key: EventKey::Endpoint(k),
                    owner_idx: 0,
                    lease_id: id,
                    first_seen: first,
                    last_seen: first,
                    ttl_seconds: 500,
                    remote: None,
                },
            )
            .unwrap();
    }
    assert!(shard.is_address_monitored(1, ip6(30)));

    shard.begin_snapshot(b"agent-snap", 200);
    shard
        .apply_event(
            &o,
            &WireEvent {
                op: LeaseOp::Snapshot,
                closed: false,
                connected: false,
                key: EventKey::Endpoint(k_seen),
                owner_idx: 0,
                lease_id: 1,
                first_seen: 100,
                last_seen: 200,
                ttl_seconds: 500,
                remote: None,
            },
        )
        .unwrap();
    assert_eq!(shard.complete_snapshot(b"agent-snap"), 1);

    // Omitted lease closed at snapshot_time=200 (kept for history, not deleted).
    assert!(matches!(
        shard.lookup(&LookupKey::Endpoint(k_omitted), 199),
        LookupOutcome::Found { closed: true, .. }
    ));
    assert_eq!(
        shard.lookup(&LookupKey::Endpoint(k_omitted), 200),
        LookupOutcome::NotFound
    );
    // Future lease (first > snapshot_time) stays open.
    assert!(matches!(
        shard.lookup(&LookupKey::Endpoint(k_future), 260),
        LookupOutcome::Found { closed: false, .. }
    ));

    // Advance past TTL (700) and horizon (1600): k_seen expires then drops cleanly.
    shard.advance_time(1100);
    assert_eq!(shard.stats().expired_leases, 2);
    assert!(!shard.is_address_monitored(1, ip6(30)));
    // Still inside history horizon for k_omitted (200 + 900 = 1100 -> removed at 1100).
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k_omitted)), 0);
    assert!(shard.history_depth(&LookupKey::Endpoint(k_seen)) == 1);

    shard.advance_time(2000);
    assert_eq!(shard.key_count(), 0);
    assert_eq!(shard.stats().expired_keys, 3);
}

#[test]
fn budget_refuses_connected_before_bound() {
    let mut shard = OwnershipShard::new(ShardConfig {
        max_entries: 10,
        bound_reserve_bps: 2_000, // 20% reserved for bound (soft limit = 8 for connected).
        ..ShardConfig::default()
    });
    let o = owner(b"agent-b", 1, b"ctr", b"wl");
    for i in 0..8u16 {
        assert!(
            shard
                .apply_event(
                    &o,
                    &WireEvent {
                        op: LeaseOp::Open,
                        closed: false,
                        connected: true,
                        key: EventKey::Endpoint(EndpointKey::new(1, 6, ip6(40), 1000 + i)),
                        owner_idx: 0,
                        lease_id: i as u64 + 1,
                        first_seen: 0,
                        last_seen: 0,
                        ttl_seconds: 600,
                        remote: None,
                    }
                )
                .unwrap()
        );
    }
    // 9th connected lease is refused.
    assert!(
        !shard
            .apply_event(
                &o,
                &WireEvent {
                    op: LeaseOp::Open,
                    closed: false,
                    connected: true,
                    key: EventKey::Endpoint(EndpointKey::new(1, 6, ip6(40), 2000)),
                    owner_idx: 0,
                    lease_id: 9,
                    first_seen: 0,
                    last_seen: 0,
                    ttl_seconds: 600,
                    remote: None,
                }
            )
            .unwrap()
    );
    // Bound leases still accepted into the reserve up to 10.
    for i in 0..2u16 {
        assert!(
            shard
                .apply_event(
                    &o,
                    &WireEvent {
                        op: LeaseOp::Open,
                        closed: false,
                        connected: false,
                        key: EventKey::Endpoint(EndpointKey::new(1, 6, ip6(40), 443 + i)),
                        owner_idx: 0,
                        lease_id: 10 + i as u64,
                        first_seen: 0,
                        last_seen: 0,
                        ttl_seconds: 600,
                        remote: None,
                    }
                )
                .unwrap()
        );
    }
    // 11th bound lease is refused.
    assert!(
        !shard
            .apply_event(
                &o,
                &WireEvent {
                    op: LeaseOp::Open,
                    closed: false,
                    connected: false,
                    key: EventKey::Endpoint(EndpointKey::new(1, 6, ip6(40), 8443)),
                    owner_idx: 0,
                    lease_id: 12,
                    first_seen: 0,
                    last_seen: 0,
                    ttl_seconds: 600,
                    remote: None,
                }
            )
            .unwrap()
    );
    let stats = shard.stats();
    assert_eq!(stats.budget_refusals_connected, 1);
    assert_eq!(stats.budget_refusals_bound, 1);
    assert_eq!(shard.key_count(), 10);
}

#[test]
fn workload_identity_cache_respects_event_precedence_and_enrichment() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    shard.put_workload_identity(1, b"agent-w", b"ctr-1", b"cached-wl");
    let key = EndpointKey::new(1, 6, ip6(50), 8080);

    // Event without workload identity picks up cache.
    let o_no_wl = owner(b"agent-w", 42, b"ctr-1", b"");
    shard
        .apply_event(
            &o_no_wl,
            &WireEvent {
                op: LeaseOp::Open,
                closed: false,
                connected: false,
                key: EventKey::Endpoint(key),
                owner_idx: 0,
                lease_id: 1,
                first_seen: 10,
                last_seen: 10,
                ttl_seconds: 600,
                remote: None,
            },
        )
        .unwrap();
    if let LookupOutcome::Found { owner_id, .. } = shard.lookup(&LookupKey::Endpoint(key), 15) {
        assert_eq!(
            shard.owner(owner_id).unwrap().workload_identity,
            b"cached-wl"
        );
    } else {
        panic!("expected cached owner");
    }

    // Enrichment OPEN with explicit workload identity overrides cached value for same lease/first_seen.
    let o_explicit = owner(b"agent-w", 42, b"ctr-1", b"event-wl");
    shard
        .apply_event(
            &o_explicit,
            &WireEvent {
                op: LeaseOp::Open,
                closed: false,
                connected: false,
                key: EventKey::Endpoint(key),
                owner_idx: 0,
                lease_id: 1,
                first_seen: 10,
                last_seen: 20,
                ttl_seconds: 600,
                remote: None,
            },
        )
        .unwrap();
    assert_eq!(shard.stats().owner_enrichments, 1);
    if let LookupOutcome::Found { owner_id, .. } = shard.lookup(&LookupKey::Endpoint(key), 15) {
        assert_eq!(
            shard.owner(owner_id).unwrap().workload_identity,
            b"event-wl"
        );
    } else {
        panic!("expected enriched owner");
    }

    let mem = shard.memory_stats();
    assert!(mem.total_allocated_bytes() > 0);
}

fn socket_ev(
    op: LeaseOp,
    key: EventKey,
    lease_id: u64,
    first_seen: i64,
    last_seen: i64,
    ttl_seconds: u32,
    closed: bool,
) -> WireEvent {
    WireEvent {
        op,
        closed,
        connected: false,
        key,
        owner_idx: 0,
        lease_id,
        first_seen,
        last_seen,
        ttl_seconds,
        remote: None,
    }
}

fn found_pid(shard: &OwnershipShard, key: &LookupKey, time: i64) -> Option<u64> {
    match shard.lookup_with_skew(key, time, 0) {
        LookupOutcome::Found { owner_id, .. } => Some(shard.owner(owner_id).unwrap().pid),
        _ => None,
    }
}

#[test]
fn byte_budget_projects_chunk_allocations_before_mutating() {
    let o = owner(b"agent-budget", 1, b"ctr", b"wl");
    let key = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(60), 4000));
    let ev = socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false);

    // The first endpoint reserves whole key, interval and wheel chunks, which
    // exceed 600 KiB; the event must be refused with nothing retained.
    let max_bytes = 600 * 1024;
    let mut shard = OwnershipShard::new(ShardConfig {
        max_bytes,
        bound_reserve_bps: 0,
        ..ShardConfig::default()
    });
    let before = shard.memory_stats();
    assert!(!shard.apply_event(&o, &ev).unwrap());
    assert_eq!(shard.memory_stats(), before);
    assert!(shard.memory_stats().total_allocated_bytes() <= max_bytes);
    assert_eq!(shard.key_count(), 0);
    assert_eq!(shard.owner_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(60)));
    assert_eq!(shard.stats().budget_refusals_bound, 1);

    // With room for those chunks the event is admitted and stays within budget.
    let max_bytes = 4 * 1024 * 1024;
    let mut shard = OwnershipShard::new(ShardConfig {
        max_bytes,
        bound_reserve_bps: 0,
        ..ShardConfig::default()
    });
    assert!(shard.apply_event(&o, &ev).unwrap());
    assert!(shard.memory_stats().total_allocated_bytes() <= max_bytes);
    assert_eq!(shard.key_count(), 1);
}

#[test]
fn op_family_and_closed_flag_are_validated_on_every_path() {
    let o = owner(b"agent-v", 1, b"", b"");
    let addr = EventKey::Address(AddrKey::new(1, ip6(70)));
    let sock = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(70), 80));
    let mut shard = OwnershipShard::new(ShardConfig::default());

    for (op, key, closed) in [
        (LeaseOp::Open, addr, false),
        (LeaseOp::Renew, addr, false),
        (LeaseOp::Close, addr, true),
        (LeaseOp::AddrOpen, sock, false),
        (LeaseOp::AddrClose, sock, true),
        (LeaseOp::Close, sock, false),
    ] {
        let ev = socket_ev(op, key, 1, 0, 0, 600, closed);
        assert!(shard.apply_event(&o, &ev).is_err(), "{op:?} {key:?}");
        let mut buf = Vec::new();
        assert!(encode_batch(&mut buf, 1, false, &[o], &[ev]).is_err());
    }
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(70)));

    // The decoder rejects the same combinations when a producer emits them.
    // Address and endpoint event bodies are 53 and 56 bytes; patch the op or
    // flags byte of the last event.
    let mut buf = Vec::new();
    let addr_close = socket_ev(LeaseOp::AddrClose, addr, 1, 0, 0, 600, true);
    encode_batch(&mut buf, 1, false, &[o], &[addr_close]).unwrap();
    let op_at = buf.len() - 53;
    let mut as_open = buf.clone();
    as_open[op_at] = LeaseOp::Open as u8;
    assert_eq!(
        shard.apply_wire_batch(&as_open),
        Err(WireError::OpFamilyMismatch { op: 0, family: 3 }.to_string())
    );
    let mut sock_buf = Vec::new();
    let close = socket_ev(LeaseOp::Close, sock, 1, 0, 0, 600, true);
    encode_batch(&mut sock_buf, 1, false, &[o], &[close]).unwrap();
    let flags_at = sock_buf.len() - 56 + 1;
    sock_buf[flags_at] = 0;
    assert_eq!(
        shard.apply_wire_batch(&sock_buf),
        Err(WireError::CloseWithoutClosedFlag.to_string())
    );
    assert_eq!(shard.key_count(), 0);
}

#[test]
fn truncated_multi_event_frame_applies_nothing() {
    let o = owner(b"agent-t", 1, b"", b"");
    let events = [
        socket_ev(
            LeaseOp::Open,
            EventKey::Endpoint(EndpointKey::new(1, 6, ip6(71), 80)),
            1,
            0,
            0,
            600,
            false,
        ),
        socket_ev(
            LeaseOp::AddrOpen,
            EventKey::Address(AddrKey::new(1, ip6(72))),
            2,
            0,
            0,
            600,
            false,
        ),
    ];
    let mut buf = Vec::new();
    encode_batch(&mut buf, 1, false, &[o], &events).unwrap();
    let mut shard = OwnershipShard::new(ShardConfig::default());
    for _ in 0..2 {
        assert_eq!(
            shard.apply_wire_batch(&buf[..buf.len() - 1]),
            Err(WireError::Truncated.to_string())
        );
    }
    assert_eq!(shard.key_count(), 0);
    assert_eq!(shard.owner_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(71)));
    assert!(!shard.is_address_monitored(1, ip6(72)));
    assert!(shard.apply_wire_batch(&buf).is_ok());
    assert!(shard.is_address_monitored(1, ip6(72)));
}

#[test]
fn close_of_retained_lease_applies_even_below_prune_cutoff() {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 900,
        prune_before: Some(-900),
        ..ShardConfig::default()
    });
    let o = owner(b"agent-p", 1, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(73), 80);
    let key = EventKey::Endpoint(k);
    assert!(
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::Open, key, 1, -2000, -2000, 3600, false)
            )
            .unwrap()
    );
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(k), 0), Some(1));
    assert!(
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::Close, key, 1, -2000, -1000, 3600, true)
            )
            .unwrap()
    );
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(k), 0), None);
    assert!(!shard.is_address_monitored(1, ip6(73)));
}

#[test]
fn stale_renewal_after_close_keeps_key_inactive_and_metadata_unchanged() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let o = owner(b"agent-s", 1, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(74), 80);
    let key = EventKey::Endpoint(k);
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false))
        .unwrap();
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Close, key, 1, 0, 60, 600, true))
        .unwrap();
    assert!(!shard.is_address_monitored(1, ip6(74)));
    let mut stale = socket_ev(LeaseOp::Renew, key, 1, 0, 30, 600, false);
    stale.remote = Some(RemoteEndpoint {
        ip: ip6(99),
        port: 443,
    });
    shard.apply_event(&o, &stale).unwrap();
    assert_eq!(shard.stats().stale_reopens_ignored, 1);
    assert!(!shard.is_address_monitored(1, ip6(74)));
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(k), 30, 0),
        LookupOutcome::Found {
            closed: true,
            remote: None,
            finish: 60,
            ..
        }
    ));
}

#[test]
fn queued_keys_move_to_earlier_deadlines() {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 900,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let o = owner(b"agent-w", 1, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(75), 80);
    let key = EventKey::Endpoint(k);
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, key, 1, 0, 0, 3600, false))
        .unwrap();
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Close, key, 1, 0, 100, 3600, true))
        .unwrap();
    // Closed at 100, the history drops at 100 + 900, not at the TTL deadline.
    shard.advance_time(999);
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k)), 1);
    shard.advance_time(1000);
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k)), 0);
    assert_eq!(shard.key_count(), 0);

    // A deadline already behind the clock fires on the next tick rather than
    // a full wheel rotation later.
    shard.advance_time(5000);
    let k2 = EndpointKey::new(1, 6, ip6(76), 80);
    shard
        .apply_event(
            &o,
            &socket_ev(
                LeaseOp::Open,
                EventKey::Endpoint(k2),
                2,
                300,
                400,
                3600,
                false,
            ),
        )
        .unwrap();
    assert!(!shard.is_address_monitored(1, ip6(76)));
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k2)), 1);
    shard.advance_time(5001);
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k2)), 0);
    assert_eq!(shard.key_count(), 0);
}

#[test]
fn snapshot_membership_is_per_lease_not_per_key() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let o1 = owner(b"agent-r", 1, b"", b"");
    let o2 = owner(b"agent-r", 2, b"", b"");
    let k = RelaxedPeerKey::new(1, 17, ip6(77), ip6(78), 53);
    let key = EventKey::RelaxedPeer(k);
    shard
        .apply_event(&o1, &socket_ev(LeaseOp::Open, key, 1, 100, 100, 600, false))
        .unwrap();
    shard
        .apply_event(&o2, &socket_ev(LeaseOp::Open, key, 2, 110, 110, 600, false))
        .unwrap();
    shard.begin_snapshot(b"agent-r", 200);
    shard
        .apply_event(
            &o1,
            &socket_ev(LeaseOp::Snapshot, key, 1, 100, 200, 600, false),
        )
        .unwrap();
    assert_eq!(shard.complete_snapshot(b"agent-r"), 1);
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::RelaxedPeer(k), 300, 0),
        LookupOutcome::Found {
            ambiguous: false,
            closed: false,
            ..
        }
    ));
    assert_eq!(found_pid(&shard, &LookupKey::RelaxedPeer(k), 300), Some(1));
}

#[test]
fn freed_key_reference_never_reaches_another_keys_history() {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 900,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let o = owner(b"agent-f", 1, b"", b"");
    let k1 = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(79), 80));
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, k1, 1, 0, 0, 10, false))
        .unwrap();
    shard.advance_time(10);
    shard.advance_time(910);
    assert_eq!(shard.key_count(), 0);

    // A different family reuses the freed interval slot; the stale endpoint
    // reference still tracked for the agent must not reach it.
    let k2 = ExactPeerKey::new(1, 6, ip6(80), 8080, ip6(81), 51000);
    shard
        .apply_event(
            &o,
            &socket_ev(
                LeaseOp::Open,
                EventKey::ExactPeer(k2),
                2,
                920,
                920,
                600,
                false,
            ),
        )
        .unwrap();
    shard.begin_snapshot(b"agent-f", 950);
    shard
        .apply_event(
            &o,
            &socket_ev(
                LeaseOp::Snapshot,
                EventKey::ExactPeer(k2),
                2,
                920,
                950,
                600,
                false,
            ),
        )
        .unwrap();
    assert_eq!(shard.complete_snapshot(b"agent-f"), 0);
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::ExactPeer(k2), 1000, 0),
        LookupOutcome::Found { closed: false, .. }
    ));
}

#[test]
fn address_leases_are_idempotent_renewable_and_snapshot_closed() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let o = owner(b"agent-a", 1, b"", b"");
    let a1 = EventKey::Address(AddrKey::new(1, ip6(82)));
    let open = socket_ev(LeaseOp::AddrOpen, a1, 1, 0, 0, 60, false);
    shard.apply_event(&o, &open).unwrap();
    shard.apply_event(&o, &open).unwrap();
    shard
        .apply_event(&o, &socket_ev(LeaseOp::AddrClose, a1, 1, 0, 10, 60, true))
        .unwrap();
    assert!(!shard.is_address_monitored(1, ip6(82)));
    // A delayed renewal of the closed lease does not resurrect it.
    shard
        .apply_event(&o, &socket_ev(LeaseOp::AddrOpen, a1, 1, 0, 5, 60, false))
        .unwrap();
    assert!(!shard.is_address_monitored(1, ip6(82)));

    // TTL expiry, extended by renewal.
    shard.advance_time(0);
    let a2 = EventKey::Address(AddrKey::new(1, ip6(83)));
    shard
        .apply_event(&o, &socket_ev(LeaseOp::AddrOpen, a2, 2, 0, 0, 60, false))
        .unwrap();
    shard
        .apply_event(&o, &socket_ev(LeaseOp::AddrOpen, a2, 2, 0, 30, 60, false))
        .unwrap();
    shard.advance_time(60);
    assert!(shard.is_address_monitored(1, ip6(83)));
    shard.advance_time(90);
    assert!(!shard.is_address_monitored(1, ip6(83)));

    // SNAPSHOT omission closes the unreported address lease only.
    let a3 = EventKey::Address(AddrKey::new(1, ip6(84)));
    let a4 = EventKey::Address(AddrKey::new(1, ip6(85)));
    for (id, key) in [(3, a3), (4, a4)] {
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::AddrOpen, key, id, 100, 100, 600, false),
            )
            .unwrap();
    }
    shard.begin_snapshot(b"agent-a", 200);
    shard
        .apply_event(
            &o,
            &socket_ev(LeaseOp::Snapshot, a3, 3, 100, 200, 600, false),
        )
        .unwrap();
    assert_eq!(shard.complete_snapshot(b"agent-a"), 1);
    assert!(shard.is_address_monitored(1, ip6(84)));
    assert!(!shard.is_address_monitored(1, ip6(85)));
}

#[test]
fn lookup_winner_is_independent_of_history_order() {
    let a1 = owner(b"agent-a", 1, b"", b"");
    let b = owner(b"agent-b", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(86), 80);
    let key = EventKey::Endpoint(k);
    let a100 = socket_ev(LeaseOp::Open, key, 1, 100, 100, 600, false);
    let a120 = socket_ev(LeaseOp::Open, key, 2, 120, 120, 600, false);
    let b110 = socket_ev(LeaseOp::Open, key, 3, 110, 110, 600, false);
    let orders: [[(&OwnerInput, &WireEvent); 3]; 3] = [
        [(&b, &b110), (&a1, &a120), (&a1, &a100)],
        [(&a1, &a100), (&a1, &a120), (&b, &b110)],
        [(&a1, &a120), (&b, &b110), (&a1, &a100)],
    ];
    for order in orders {
        let mut shard = OwnershipShard::new(ShardConfig::default());
        for (o, ev) in order {
            shard.apply_event(o, ev).unwrap();
        }
        // The newest first_seen (120, agent-a) wins regardless of order.
        match shard.lookup_with_skew(&LookupKey::Endpoint(k), 130, 0) {
            LookupOutcome::Found {
                owner_id,
                first_seen,
                competing_owners,
                ..
            } => {
                assert_eq!(shard.owner(owner_id).unwrap().pid, 1);
                assert_eq!(first_seen, 120);
                assert_eq!(competing_owners, 1);
            }
            other => panic!("unexpected lookup outcome: {other:?}"),
        }
    }
}

#[test]
fn history_cap_never_evicts_current_owner_for_older_arrival() {
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    let current = owner(b"agent-c", 2, b"", b"");
    let old = owner(b"agent-c", 1, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(87), 80);
    let key = EventKey::Endpoint(k);
    shard
        .apply_event(
            &current,
            &socket_ev(LeaseOp::Open, key, 2, 100, 100, 3600, false),
        )
        .unwrap();
    shard
        .apply_event(
            &old,
            &socket_ev(LeaseOp::Open, key, 1, -100, -50, 3600, true),
        )
        .unwrap();
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k)), 1);
    assert_eq!(shard.stats().history_evicted, 1);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(k), 200), Some(2));
    assert!(shard.is_address_monitored(1, ip6(87)));
}

#[test]
fn lifecycle_events_keep_owner_after_workload_cache_is_populated() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let o = owner(b"agent-l", 7, b"ctr-l", b"");
    let k = EndpointKey::new(1, 6, ip6(88), 80);
    let key = EventKey::Endpoint(k);
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false))
        .unwrap();
    shard.put_workload_identity(1, b"agent-l", b"ctr-l", b"late-wl");
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Renew, key, 1, 0, 100, 600, false)),
        Ok(true)
    );
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Close, key, 1, 0, 200, 600, true)),
        Ok(true)
    );
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(k), 150, 0),
        LookupOutcome::Found {
            closed: true,
            finish: 200,
            ..
        }
    ));
    assert_eq!(shard.owner_count(), 1);
}

#[test]
fn late_conflict_counts_changed_range_before_cutoff_only() {
    let mut shard = OwnershipShard::new(ShardConfig {
        late_cutoff_secs: Some(150),
        ..ShardConfig::default()
    });
    let a = owner(b"agent-a", 1, b"", b"");
    let b = owner(b"agent-b", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(89), 80);
    let key = EventKey::Endpoint(k);

    // Overlap begins only at 200, after the cutoff: not late.
    shard
        .apply_event(&b, &socket_ev(LeaseOp::Open, key, 10, 200, 200, 600, false))
        .unwrap();
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Open, key, 11, 100, 100, 20, false))
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 0);

    // A competing owner from 130 does not overlap [100, 120).
    let c = owner(b"agent-c", 3, b"", b"");
    shard
        .apply_event(&c, &socket_ev(LeaseOp::Open, key, 12, 130, 130, 600, false))
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 0);

    // Renewing [100, 120) to [100, 160) crosses the owner at 130 before 150.
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Renew, key, 11, 100, 140, 20, false))
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 1);
}

#[test]
fn connected_remote_is_returned_per_interval() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let o1 = owner(b"agent-x", 1, b"", b"");
    let o2 = owner(b"agent-x", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(90), 40000);
    let key = EventKey::Endpoint(k);
    let r1 = RemoteEndpoint {
        ip: ip6(91),
        port: 443,
    };
    let r2 = RemoteEndpoint {
        ip: ip6(92),
        port: 8443,
    };
    let mut first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false);
    first.connected = true;
    first.remote = Some(r1);
    shard.apply_event(&o1, &first).unwrap();
    shard
        .apply_event(&o1, &socket_ev(LeaseOp::Close, key, 1, 0, 100, 600, true))
        .unwrap();
    let mut second = socket_ev(LeaseOp::Open, key, 2, 200, 200, 600, false);
    second.connected = true;
    second.remote = Some(r2);
    shard.apply_event(&o2, &second).unwrap();
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(k), 50, 0),
        LookupOutcome::Found { remote: Some(r), connected: true, .. } if r == r1
    ));
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(k), 250, 0),
        LookupOutcome::Found { remote: Some(r), connected: true, .. } if r == r2
    ));
}

fn budget_config(max_bytes: usize) -> ShardConfig {
    ShardConfig {
        horizon_secs: 900,
        max_bytes,
        bound_reserve_bps: 0,
        ..ShardConfig::default()
    }
}

#[test]
fn byte_admission_refuses_one_byte_short_and_admits_exact_fit() {
    // Oracle: the bytes an event actually adds on an unbounded twin shard. A
    // budget one byte short must refuse it unchanged; an exact fit admits it.
    let cmdline = [b'x'; 200];
    let mut long = owner(b"agent-exact", 9, b"ctr-exact", b"wl-exact");
    long.cmdline = &cmdline;
    let small = owner(b"agent-addr", 1, b"", b"");
    let cases = [
        (
            long,
            socket_ev(
                LeaseOp::Open,
                EventKey::Endpoint(EndpointKey::new(1, 6, ip6(100), 80)),
                1,
                0,
                0,
                600,
                false,
            ),
        ),
        (
            small,
            socket_ev(
                LeaseOp::AddrOpen,
                EventKey::Address(AddrKey::new(1, ip6(101))),
                2,
                0,
                0,
                600,
                false,
            ),
        ),
        (
            small,
            socket_ev(
                LeaseOp::AddrClose,
                EventKey::Address(AddrKey::new(1, ip6(102))),
                3,
                0,
                30,
                600,
                true,
            ),
        ),
    ];
    for (o, ev) in cases {
        let mut probe = OwnershipShard::new(budget_config(usize::MAX));
        assert_eq!(probe.apply_event(&o, &ev), Ok(true));
        let need = probe.memory_stats().total_allocated_bytes();

        let mut tight = OwnershipShard::new(budget_config(need - 1));
        let before = tight.memory_stats();
        assert_eq!(tight.apply_event(&o, &ev), Ok(false), "{ev:?}");
        assert_eq!(tight.memory_stats(), before);

        let mut exact = OwnershipShard::new(budget_config(need));
        assert_eq!(exact.apply_event(&o, &ev), Ok(true), "{ev:?}");
        assert_eq!(exact.memory_stats().total_allocated_bytes(), need);
    }
}

fn fill_budget_shard(shard: &mut OwnershipShard) -> bool {
    let o = owner(b"agent-full", 1, b"", b"");
    shard.advance_time(0);
    let mut admitted = true;
    for n in 0..2u8 {
        let key = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(110 + n), 80));
        let ev = socket_ev(LeaseOp::Open, key, 1 + n as u64, 0, 0, 3600, false);
        admitted &= shard.apply_event(&o, &ev) == Ok(true);
    }
    for n in 0..4u8 {
        let key = EventKey::Address(AddrKey::new(1, ip6(120 + n)));
        let ev = socket_ev(LeaseOp::AddrOpen, key, 10 + n as u64, 0, 0, 3600, false);
        admitted &= shard.apply_event(&o, &ev) == Ok(true);
    }
    admitted
}

#[test]
fn closing_expiring_and_rescheduling_never_grow_a_full_shard() {
    // Oracle: the configured byte ceiling, set to exactly what the opens use.
    let mut probe = OwnershipShard::new(budget_config(usize::MAX));
    assert!(fill_budget_shard(&mut probe));
    let full = probe.memory_stats().total_allocated_bytes();
    let mut shard = OwnershipShard::new(budget_config(full));
    assert!(fill_budget_shard(&mut shard));
    let within = |shard: &OwnershipShard| {
        assert_accounting(shard);
        assert!(shard.memory_stats().total_allocated_bytes() <= full);
    };
    within(&shard);

    // Retained maps cannot grow past the ceiling either.
    assert!(!shard.put_workload_identity(1, b"agent-full", b"ctr", b"wl"));
    assert!(!shard.begin_snapshot(b"agent-other", 50));
    within(&shard);

    let o = owner(b"agent-full", 1, b"", b"");
    let k1 = EndpointKey::new(1, 6, ip6(110), 80);
    // Closing the only socket on an address frees its presence slot.
    let close = socket_ev(
        LeaseOp::Close,
        EventKey::Endpoint(k1),
        1,
        0,
        100,
        3600,
        true,
    );
    assert_eq!(shard.apply_event(&o, &close), Ok(true));
    assert!(!shard.is_address_monitored(1, ip6(110)));
    within(&shard);
    // Closing an address lease moves its expiry earlier inside a full heap.
    let addr_close = socket_ev(
        LeaseOp::AddrClose,
        EventKey::Address(AddrKey::new(1, ip6(120))),
        10,
        0,
        100,
        3600,
        true,
    );
    assert_eq!(shard.apply_event(&o, &addr_close), Ok(true));
    within(&shard);

    // Closed at 100, the history drops at 100 + 900 rather than at 3600.
    shard.advance_time(999);
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k1)), 1);
    within(&shard);
    shard.advance_time(1000);
    assert_eq!(shard.history_depth(&LookupKey::Endpoint(k1)), 0);
    within(&shard);

    shard.advance_time(3600);
    assert!(!shard.is_address_monitored(1, ip6(111)));
    assert!(!shard.is_address_monitored(1, ip6(121)));
    within(&shard);
    shard.advance_time(4500);
    assert_eq!(shard.key_count(), 0);
    within(&shard);
}

#[test]
fn delayed_renewal_and_close_after_expiry_match_replay() {
    // Oracle: a replay that applies the same events before any clock advance.
    let o = owner(b"agent-e", 1, b"", b"");
    let k1 = EndpointKey::new(1, 6, ip6(130), 80);
    let k2 = EndpointKey::new(1, 6, ip6(131), 80);
    let a1 = EventKey::Address(AddrKey::new(1, ip6(132)));
    let a2 = EventKey::Address(AddrKey::new(1, ip6(133)));
    let opens = [
        socket_ev(LeaseOp::Open, EventKey::Endpoint(k1), 1, 0, 0, 60, false),
        socket_ev(LeaseOp::Open, EventKey::Endpoint(k2), 2, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, a1, 3, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, a2, 4, 0, 0, 60, false),
    ];
    // Observed before the TTL lapsed at 60, delivered after it.
    let delayed = [
        socket_ev(LeaseOp::Renew, EventKey::Endpoint(k1), 1, 0, 50, 60, false),
        socket_ev(LeaseOp::Close, EventKey::Endpoint(k2), 2, 0, 40, 60, true),
        socket_ev(LeaseOp::AddrOpen, a1, 3, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrClose, a2, 4, 0, 40, 60, true),
    ];

    let mut live = OwnershipShard::new(ShardConfig::default());
    live.advance_time(0);
    for ev in &opens {
        live.apply_event(&o, ev).unwrap();
    }
    live.advance_time(61);
    for last in 130..=133 {
        assert!(!live.is_address_monitored(1, ip6(last)));
    }
    for ev in &delayed {
        assert_eq!(live.apply_event(&o, ev), Ok(true));
    }

    let mut replay = OwnershipShard::new(ShardConfig::default());
    for ev in opens.iter().chain(&delayed) {
        replay.apply_event(&o, ev).unwrap();
    }
    replay.advance_time(61);

    for shard in [&live, &replay] {
        assert_eq!(found_pid(shard, &LookupKey::Endpoint(k1), 100), Some(1));
        assert_eq!(found_pid(shard, &LookupKey::Endpoint(k1), 110), None);
        assert_eq!(found_pid(shard, &LookupKey::Endpoint(k2), 39), Some(1));
        assert_eq!(found_pid(shard, &LookupKey::Endpoint(k2), 45), None);
        assert!(shard.is_address_monitored(1, ip6(130)));
        assert!(!shard.is_address_monitored(1, ip6(131)));
        assert!(shard.is_address_monitored(1, ip6(132)));
        assert!(!shard.is_address_monitored(1, ip6(133)));
    }
    for t in [0, 39, 45, 60, 100, 109, 110] {
        for k in [k1, k2] {
            assert_eq!(
                live.lookup_with_skew(&LookupKey::Endpoint(k), t, 0),
                replay.lookup_with_skew(&LookupKey::Endpoint(k), t, 0),
                "time {t}"
            );
        }
    }

    for shard in [&mut live, &mut replay] {
        shard.advance_time(110);
        assert!(!shard.is_address_monitored(1, ip6(130)));
        assert!(!shard.is_address_monitored(1, ip6(132)));
    }
}

#[test]
fn address_close_delivered_before_its_open_stays_closed() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let o = owner(b"agent-c", 1, b"", b"");
    let a = EventKey::Address(AddrKey::new(1, ip6(134)));
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::AddrClose, a, 1, 10, 30, 600, true)),
        Ok(true)
    );
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::AddrOpen, a, 1, 10, 10, 600, false)),
        Ok(true)
    );
    assert!(!shard.is_address_monitored(1, ip6(134)));
    assert_eq!(shard.stats().stale_reopens_ignored, 1);
}

#[test]
fn address_lease_keys_count_against_max_entries() {
    let o = owner(b"agent-m", 1, b"", b"");
    let addr = |last: u8| EventKey::Address(AddrKey::new(1, ip6(last)));
    let mut shard = OwnershipShard::new(ShardConfig {
        max_entries: 1,
        horizon_secs: 100,
        bound_reserve_bps: 0,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let open = |key, lease, at| socket_ev(LeaseOp::AddrOpen, key, lease, at, at, 60, false);
    assert_eq!(shard.apply_event(&o, &open(addr(135), 1, 0)), Ok(true));
    assert_eq!(shard.apply_event(&o, &open(addr(136), 2, 0)), Ok(false));
    let socket = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(137), 80));
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Open, socket, 3, 0, 0, 60, false)),
        Ok(false)
    );
    // Renewing the tracked key needs no new entry.
    assert_eq!(
        shard.apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr(135), 1, 0, 10, 60, false)
        ),
        Ok(true)
    );
    // Retiring the lease past the horizon releases its entry.
    assert_eq!(
        shard.apply_event(
            &o,
            &socket_ev(LeaseOp::AddrClose, addr(135), 1, 0, 20, 60, true)
        ),
        Ok(true)
    );
    shard.advance_time(120);
    assert_eq!(shard.apply_event(&o, &open(addr(136), 2, 120)), Ok(true));

    // Address presence derived from a socket key is not a second entry.
    let mut shard = OwnershipShard::new(ShardConfig {
        max_entries: 2,
        bound_reserve_bps: 0,
        ..ShardConfig::default()
    });
    let socket = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(138), 80));
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Open, socket, 4, 0, 0, 60, false)),
        Ok(true)
    );
    assert_eq!(shard.apply_event(&o, &open(addr(138), 5, 0)), Ok(true));
}

#[test]
fn history_cap_eviction_is_independent_of_arrival_order() {
    // Oracle: the lookup tie-break, under which the smaller agent_id wins for
    // equal container presence and first_seen.
    let a = owner(b"agent-a", 1, b"", b"");
    let b = owner(b"agent-b", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(139), 80);
    let key = EventKey::Endpoint(k);
    let ev_a = socket_ev(LeaseOp::Open, key, 1, 100, 100, 600, false);
    let ev_b = socket_ev(LeaseOp::Open, key, 2, 100, 100, 600, false);
    for order in [[(&a, &ev_a), (&b, &ev_b)], [(&b, &ev_b), (&a, &ev_a)]] {
        let mut shard = OwnershipShard::new(ShardConfig {
            history_cap: 1,
            ..ShardConfig::default()
        });
        for (o, ev) in order {
            shard.apply_event(o, ev).unwrap();
        }
        assert_eq!(shard.history_depth(&LookupKey::Endpoint(k)), 1);
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(k), 200), Some(1));
    }
}

#[test]
fn redelivered_older_open_never_overwrites_newer_enrichment() {
    let mut shard = OwnershipShard::new(ShardConfig::default());
    let plain = owner(b"agent-n", 5, b"ctr-n", b"");
    let enriched = owner(b"agent-n", 5, b"ctr-n", b"wl-new");
    let k = EndpointKey::new(1, 6, ip6(140), 40000);
    let key = EventKey::Endpoint(k);
    let r_old = RemoteEndpoint {
        ip: ip6(141),
        port: 443,
    };
    let r_new = RemoteEndpoint {
        ip: ip6(142),
        port: 443,
    };
    let mut open = socket_ev(LeaseOp::Open, key, 1, 10, 10, 600, false);
    open.connected = true;
    open.remote = Some(r_old);
    let mut enrich = socket_ev(LeaseOp::Open, key, 1, 10, 20, 600, false);
    enrich.connected = true;
    enrich.remote = Some(r_new);

    shard.apply_event(&plain, &open).unwrap();
    shard.apply_event(&enriched, &enrich).unwrap();
    shard.apply_event(&plain, &open).unwrap();
    match shard.lookup_with_skew(&LookupKey::Endpoint(k), 15, 0) {
        LookupOutcome::Found {
            owner_id, remote, ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().workload_identity, b"wl-new");
            assert_eq!(remote, Some(r_new));
        }
        other => panic!("expected owner, got {other:?}"),
    }
}

#[test]
fn unspecified_executable_state_is_rejected_not_coerced() {
    let mut o = owner(b"agent-x", 1, b"", b"");
    o.exec_ownership = Some(OwnerExecOwnership {
        state: 0,
        package_name: b"synthetic-pkg",
        installed_version: b"1.0.0",
        executable_path: b"/usr/bin/synthetic-svc",
    });
    let ev = socket_ev(
        LeaseOp::Open,
        EventKey::Endpoint(EndpointKey::new(1, 6, ip6(143), 80)),
        1,
        0,
        0,
        600,
        false,
    );
    let mut shard = OwnershipShard::new(ShardConfig::default());
    assert!(shard.apply_event(&o, &ev).is_err());
    assert_eq!(shard.key_count(), 0);
    assert_eq!(shard.owner_count(), 0);
    let mut buf = Vec::new();
    assert_eq!(
        encode_batch(&mut buf, 1, false, &[o], &[ev]),
        Err(WireError::UnspecifiedExecState)
    );
}

/// The O(1) admission total must equal the full traversal used for reporting.
fn assert_accounting(shard: &OwnershipShard) {
    assert_eq!(
        shard.accounted_bytes(),
        shard.memory_stats().total_allocated_bytes()
    );
}

#[test]
fn refused_snapshot_member_is_never_closed_as_omitted() {
    // Oracle: the SNAPSHOT contract closes only leases the agent did not
    // report. A reported lease whose membership cannot be recorded must stay
    // open, so the snapshot is treated as incomplete.
    let o = owner(b"agent-s", 1, b"", b"");
    let socket = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(150), 80));
    let addr = EventKey::Address(AddrKey::new(1, ip6(151)));
    let fill = |shard: &mut OwnershipShard| {
        let socket_open = socket_ev(LeaseOp::Open, socket, 1, 0, 0, 600, false);
        let addr_open = socket_ev(LeaseOp::AddrOpen, addr, 2, 0, 0, 600, false);
        shard.apply_event(&o, &socket_open) == Ok(true)
            && shard.apply_event(&o, &addr_open) == Ok(true)
            && shard.begin_snapshot(b"agent-s", 100)
    };
    for (member, ip) in [
        (
            socket_ev(LeaseOp::Snapshot, socket, 1, 0, 100, 600, false),
            150,
        ),
        (
            socket_ev(LeaseOp::Snapshot, addr, 2, 0, 100, 600, false),
            151,
        ),
    ] {
        let mut probe = OwnershipShard::new(budget_config(usize::MAX));
        assert!(fill(&mut probe));
        let full = probe.memory_stats().total_allocated_bytes();
        let mut shard = OwnershipShard::new(budget_config(full));
        assert!(fill(&mut shard));

        // Recording the member would grow the empty seen set: refused.
        assert_eq!(shard.apply_event(&o, &member), Ok(false));
        assert_eq!(shard.complete_snapshot(b"agent-s"), 0);
        assert_eq!(shard.stats().incomplete_snapshots, 1);
        assert_eq!(shard.stats().snapshot_omitted_closed, 0);
        assert!(shard.is_address_monitored(1, ip6(ip)));
        assert!(matches!(
            shard.lookup_with_skew(
                &LookupKey::Endpoint(EndpointKey::new(1, 6, ip6(150), 80)),
                200,
                0
            ),
            LookupOutcome::Found { closed: false, .. }
        ));
        assert_accounting(&shard);
    }
}

#[test]
fn many_same_agent_closes_compact_tracking_within_a_full_budget() {
    // Oracle: the byte ceiling set to exactly what the opens use, and the
    // count of leases left open (300 opened, 250 closed) that a later empty
    // snapshot must close as omitted.
    let o = owner(b"agent-many", 1, b"", b"");
    let key = |n: u16| EventKey::Endpoint(EndpointKey::new(1, 6, ip6((n % 200) as u8), 1000 + n));
    let fill = |shard: &mut OwnershipShard| {
        let mut ok = shard.begin_snapshot(b"agent-many", 0);
        shard.complete_snapshot(b"agent-many");
        for n in 0..300u16 {
            let ev = socket_ev(LeaseOp::Open, key(n), n as u64, 0, 0, 600, false);
            ok &= shard.apply_event(&o, &ev) == Ok(true);
        }
        ok
    };
    let mut probe = OwnershipShard::new(budget_config(usize::MAX));
    assert!(fill(&mut probe));
    let full = probe.memory_stats().total_allocated_bytes();
    let mut shard = OwnershipShard::new(budget_config(full));
    assert!(fill(&mut shard));

    for n in 0..250u16 {
        let ev = socket_ev(LeaseOp::Close, key(n), n as u64, 0, 10, 600, true);
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
        assert_accounting(&shard);
        assert!(shard.memory_stats().total_allocated_bytes() <= full);
    }
    assert!(shard.begin_snapshot(b"agent-many", 20));
    assert_eq!(shard.complete_snapshot(b"agent-many"), 50);
    assert_accounting(&shard);
    assert!(shard.memory_stats().total_allocated_bytes() <= full);
}

#[test]
fn running_byte_total_matches_full_traversal_through_lifecycle() {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let o = owner(b"agent-t", 1, b"ctr-t", b"");
    assert_accounting(&shard);
    assert!(shard.put_workload_identity(1, b"agent-t", b"ctr-t", b"wl-short"));
    assert!(shard.put_workload_identity(1, b"agent-t", b"ctr-t", b"wl-much-longer"));
    assert!(shard.put_workload_identity(2, b"agent-new", b"ctr-x", b"wl"));
    assert_accounting(&shard);
    for n in 0..20u8 {
        let socket = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(160 + n), 80));
        let addr = EventKey::Address(AddrKey::new(1, ip6(190 + n)));
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::Open, socket, n as u64, 0, 0, 50, false),
            )
            .unwrap();
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::AddrOpen, addr, 100 + n as u64, 0, 0, 50, false),
            )
            .unwrap();
        assert_accounting(&shard);
    }
    assert!(shard.begin_snapshot(b"agent-t", 10));
    assert!(shard.begin_snapshot(b"agent-t", 10));
    for n in 0..10u8 {
        let socket = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(160 + n), 80));
        let addr = EventKey::Address(AddrKey::new(1, ip6(190 + n)));
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::Snapshot, socket, n as u64, 0, 10, 50, false),
            )
            .unwrap();
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::Snapshot, addr, 100 + n as u64, 0, 10, 50, false),
            )
            .unwrap();
        assert_accounting(&shard);
    }
    assert_eq!(shard.complete_snapshot(b"agent-t"), 20);
    assert_accounting(&shard);
    shard.advance_time(60);
    assert_accounting(&shard);
    shard.advance_time(200);
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(190)));
    assert_accounting(&shard);
}

#[test]
fn delayed_snapshot_closes_expired_leases_past_tracking_compaction() {
    // Oracle: the SNAPSHOT contract (an omitted lease ends at the snapshot
    // time) and a replay that applies the snapshot before the clock moves.
    // 129 keys exceed the 128-key compaction slack.
    let o = owner(b"agent-d", 1, b"", b"");
    let key = |n: u16| EndpointKey::new(1, 6, ip6((n % 200) as u8), 2000 + n);
    let open_all = |shard: &mut OwnershipShard| {
        for n in 0..129u16 {
            let ev = socket_ev(
                LeaseOp::Open,
                EventKey::Endpoint(key(n)),
                n as u64,
                0,
                0,
                60,
                false,
            );
            assert_eq!(shard.apply_event(&o, &ev), Ok(true));
        }
    };
    let snapshot = |shard: &mut OwnershipShard, at: i64| {
        assert!(shard.begin_snapshot(b"agent-d", at));
        shard.complete_snapshot(b"agent-d")
    };

    let mut replay = OwnershipShard::new(ShardConfig::default());
    open_all(&mut replay);
    assert_eq!(snapshot(&mut replay, 40), 129);
    replay.advance_time(61);

    let mut live = OwnershipShard::new(ShardConfig::default());
    live.advance_time(0);
    open_all(&mut live);
    live.advance_time(61);
    assert_eq!(snapshot(&mut live, 40), 129);

    // A later snapshot past the expiry closes nothing but must not forget
    // the expired leases a delayed, earlier snapshot still closes.
    let mut later_first = OwnershipShard::new(ShardConfig::default());
    later_first.advance_time(0);
    open_all(&mut later_first);
    later_first.advance_time(61);
    assert_eq!(snapshot(&mut later_first, 70), 0);
    assert_eq!(snapshot(&mut later_first, 40), 129);

    for shard in [&replay, &live, &later_first] {
        for n in 0..129u16 {
            let k = LookupKey::Endpoint(key(n));
            assert_eq!(found_pid(shard, &k, 39), Some(1));
            assert_eq!(found_pid(shard, &k, 50), None);
        }
    }
}

#[test]
fn earlier_terminal_evidence_wins_regardless_of_arrival_order() {
    // Oracle: a lease ends at its earliest terminal observation, so a CLOSE
    // and an omitting SNAPSHOT give the same history in either order.
    let o = owner(b"agent-o", 1, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(170), 80);
    let sk = EventKey::Endpoint(k);
    let open = socket_ev(LeaseOp::Open, sk, 1, 0, 0, 600, false);
    let close = |at: i64| socket_ev(LeaseOp::Close, sk, 1, 0, at, 600, true);
    #[derive(Clone, Copy)]
    enum Step {
        Close(i64),
        Snapshot(i64),
    }
    let run = |steps: [Step; 2]| {
        let mut shard = OwnershipShard::new(ShardConfig::default());
        shard.apply_event(&o, &open).unwrap();
        for step in steps {
            match step {
                Step::Close(at) => assert_eq!(shard.apply_event(&o, &close(at)), Ok(true)),
                Step::Snapshot(at) => {
                    assert!(shard.begin_snapshot(b"agent-o", at));
                    shard.complete_snapshot(b"agent-o");
                }
            }
        }
        shard
    };
    for (a, b) in [
        (Step::Snapshot(200), Step::Close(100)),
        (Step::Close(200), Step::Snapshot(100)),
        (Step::Close(200), Step::Close(100)),
    ] {
        for shard in [run([a, b]), run([b, a])] {
            let lk = LookupKey::Endpoint(k);
            assert_eq!(found_pid(&shard, &lk, 99), Some(1));
            assert_eq!(found_pid(&shard, &lk, 100), None);
            assert_eq!(found_pid(&shard, &lk, 150), None);
            assert!(!shard.is_address_monitored(1, ip6(170)));
        }
    }

    // Address leases: a retained lease occupies the only entry until its
    // earliest close plus the 100 s horizon (200), so a second address is
    // admitted at 250 only if the earlier close was kept.
    let addr = EventKey::Address(AddrKey::new(1, ip6(171)));
    let other = EventKey::Address(AddrKey::new(1, ip6(172)));
    let addr_open = socket_ev(LeaseOp::AddrOpen, addr, 1, 0, 0, 600, false);
    let addr_close = |at: i64| socket_ev(LeaseOp::AddrClose, addr, 1, 0, at, 600, true);
    let run_addr = |steps: [Step; 2]| {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            max_entries: 1,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        shard.apply_event(&o, &addr_open).unwrap();
        for step in steps {
            match step {
                Step::Close(at) => {
                    assert_eq!(shard.apply_event(&o, &addr_close(at)), Ok(true))
                }
                Step::Snapshot(at) => {
                    assert!(shard.begin_snapshot(b"agent-o", at));
                    shard.complete_snapshot(b"agent-o");
                }
            }
        }
        shard.advance_time(250);
        let next = socket_ev(LeaseOp::AddrOpen, other, 2, 250, 250, 600, false);
        shard.apply_event(&o, &next)
    };
    for (a, b) in [
        (Step::Snapshot(200), Step::Close(100)),
        (Step::Close(200), Step::Snapshot(100)),
        (Step::Close(200), Step::Close(100)),
    ] {
        assert_eq!(run_addr([a, b]), Ok(true));
        assert_eq!(run_addr([b, a]), Ok(true));
    }
}

#[test]
fn expiry_beyond_the_32_bit_epoch_offset_fires_on_time() {
    // Oracle: a lease with a 10 s TTL observed at 2^31 s (past the i32 offset
    // from the default epoch of 0) must stop counting as presence 10 s later.
    let o = owner(b"agent-w", 1, b"", b"");
    let t0: i64 = 1 << 31;
    let mut shard = OwnershipShard::new(ShardConfig::default());
    shard.advance_time(t0);
    let short = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(173), 80));
    let long = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(174), 80));
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, short, 1, t0, t0, 10, false))
        .unwrap();
    shard
        .apply_event(
            &o,
            &socket_ev(LeaseOp::Open, long, 2, t0, t0, u32::MAX, false),
        )
        .unwrap();
    shard.advance_time(t0 + 9);
    assert!(shard.is_address_monitored(1, ip6(173)));
    shard.advance_time(t0 + 11);
    assert!(!shard.is_address_monitored(1, ip6(173)));
    assert!(shard.is_address_monitored(1, ip6(174)));

    // A TTL far past any wheel horizon still expires exactly at its finish.
    let finish = t0 + u32::MAX as i64;
    shard.advance_time(t0 + (1 << 30) + 100);
    assert!(shard.is_address_monitored(1, ip6(174)));
    shard.advance_time(finish - 1);
    assert!(shard.is_address_monitored(1, ip6(174)));
    shard.advance_time(finish);
    assert!(!shard.is_address_monitored(1, ip6(174)));
}

#[test]
fn address_history_is_capped_per_address_with_counted_evictions() {
    // Oracle: history_cap = 1 retains a single lease generation per address,
    // and dropping an in-horizon generation counts as a history eviction.
    let o = owner(b"agent-h", 1, b"", b"");
    let a = EventKey::Address(AddrKey::new(1, ip6(175)));
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    for lease in 1..=5u64 {
        let at = lease as i64 * 10;
        shard
            .apply_event(
                &o,
                &socket_ev(LeaseOp::AddrOpen, a, lease, at, at, 600, false),
            )
            .unwrap();
    }
    assert_eq!(shard.stats().history_evicted, 4);
    assert!(shard.is_address_monitored(1, ip6(175)));

    // Closing the one retained (newest) lease leaves nothing active.
    shard
        .apply_event(&o, &socket_ev(LeaseOp::AddrClose, a, 5, 50, 60, 600, true))
        .unwrap();
    assert!(!shard.is_address_monitored(1, ip6(175)));

    // An older generation ranks below the retained one and is dropped.
    shard
        .apply_event(&o, &socket_ev(LeaseOp::AddrOpen, a, 6, 0, 0, 30, false))
        .unwrap();
    assert_eq!(shard.stats().history_evicted, 5);
    assert!(!shard.is_address_monitored(1, ip6(175)));
}

mod counting_alloc {
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::Cell;

    /// Counts live heap bytes per thread: an allocator-level oracle that is
    /// independent of the store's own byte estimates.
    struct CountingAlloc;

    thread_local! {
        static LIVE: Cell<isize> = const { Cell::new(0) };
    }

    fn add(delta: isize) {
        let _ = LIVE.try_with(|live| live.set(live.get() + delta));
    }

    pub(super) fn live_bytes() -> isize {
        LIVE.with(Cell::get)
    }

    unsafe impl GlobalAlloc for CountingAlloc {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            let ptr = unsafe { System.alloc(layout) };
            if !ptr.is_null() {
                add(layout.size() as isize);
            }
            ptr
        }

        unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
            let ptr = unsafe { System.alloc_zeroed(layout) };
            if !ptr.is_null() {
                add(layout.size() as isize);
            }
            ptr
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            unsafe { System.dealloc(ptr, layout) };
            add(-(layout.size() as isize));
        }

        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
            let new_ptr = unsafe { System.realloc(ptr, layout, new_size) };
            if !new_ptr.is_null() {
                add(new_size as isize - layout.size() as isize);
            }
            new_ptr
        }
    }

    #[global_allocator]
    static GLOBAL: CountingAlloc = CountingAlloc;
}

#[test]
fn map_estimates_cover_real_allocation_through_deletion_churn() {
    // Oracle: the bytes the allocator actually hands a std HashMap. Removing
    // from a full table can leave tombstones that lower capacity() without
    // freeing buckets; the next insert may then double the table.
    use crate::slab::PeakMap;
    use counting_alloc::live_bytes;

    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    let mut rand = move || {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        state >> 33
    };
    let mut resizes_after_removal = 0;
    for attempt in 0..200u64 {
        let mut keys = Vec::with_capacity(64);
        let base = live_bytes();
        let mut map: PeakMap<u64, u64> = PeakMap::new();
        let mut removed_any = false;
        for step in 0..60u64 {
            let next = (attempt << 32) + step;
            if step >= 28 {
                let victim = keys.swap_remove(rand() as usize % keys.len());
                let before = live_bytes();
                map.remove(&victim);
                assert_eq!(live_bytes(), before);
                removed_any = true;
            }
            let projected = map.insert_growth_bytes();
            let before = live_bytes();
            map.insert(next, next);
            let real = live_bytes() - before;
            keys.push(next);
            assert!(
                real <= projected as isize,
                "attempt {attempt} step {step}: grew {real} bytes, projected {projected}"
            );
            if real > 0 && removed_any {
                resizes_after_removal += 1;
            }
            assert!(map.alloc_bytes() as isize >= live_bytes() - base);
        }
        drop(keys);
        drop(map);
    }
    assert!(
        resizes_after_removal > 0,
        "churn never resized a table with tombstones"
    );
}

#[test]
fn delayed_renew_after_post_expiry_omission_snapshot_stays_closed() {
    let o = owner(b"agent-snap", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(201), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr = AddrKey::new(1, ip6(202));
    let addr_ev = EventKey::Address(addr);
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 900,
        ..ShardConfig::default()
    });
    shard.advance_time(0);

    // Socket: open [0, 60), expire at 61, empty snapshot at 70, delayed renew at 50 TTL 60.
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false))
        .unwrap();
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-snap", 70));
    assert_eq!(shard.complete_snapshot(b"agent-snap"), 0);
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false)),
        Ok(true)
    );
    assert_eq!(shard.stats().snapshot_omitted_closed, 1);
    assert!(!shard.is_address_monitored(1, ip6(201)));
    assert_eq!(
        shard.lookup_with_skew(&LookupKey::Endpoint(sock), 70, 0),
        LookupOutcome::NotFound
    );
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 69, 0) {
        LookupOutcome::Found { finish, closed, .. } => {
            assert_eq!(finish, 70);
            assert!(closed);
        }
        other => panic!("expected closed interval clamped to 70, got {other:?}"),
    }
    // Later renewal still sees terminal closure.
    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 80, 60, false)),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 1);
    assert!(!shard.is_address_monitored(1, ip6(201)));
    assert_accounting(&shard);

    // Address: open [0, 60), expire at 61, empty snapshot at 70, delayed renew at 50 TTL 60.
    shard
        .apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
        )
        .unwrap();
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-snap", 70));
    assert_eq!(shard.complete_snapshot(b"agent-snap"), 0);
    assert_eq!(
        shard.apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().snapshot_omitted_closed, 2);
    assert!(!shard.is_address_monitored(1, ip6(202)));
    assert_eq!(
        shard.apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 80, 60, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert!(!shard.is_address_monitored(1, ip6(202)));
    assert_accounting(&shard);

    shard.advance_time(970);
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(202)));
    assert_accounting(&shard);
}

#[test]
fn evicted_closed_lease_does_not_resurrect_on_redelivered_open() {
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(203), 8080);
    let sock_ev = EventKey::Endpoint(sock);
    let addr = AddrKey::new(1, ip6(204));
    let addr_ev = EventKey::Address(addr);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 900,
        ..ShardConfig::default()
    });
    assert_eq!(shard.memory_stats().sidecars_bytes, 0);
    shard.advance_time(0);

    // Socket: A opens (0, TTL 600), closes at 10, B (20..30) evicts A inside horizon.
    shard
        .apply_event(
            &o_a,
            &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 600, false),
        )
        .unwrap();
    shard
        .apply_event(
            &o_a,
            &socket_ev(LeaseOp::Close, sock_ev, 1, 0, 10, 600, true),
        )
        .unwrap();
    shard
        .apply_event(
            &o_b,
            &socket_ev(LeaseOp::Open, sock_ev, 2, 20, 20, 10, false),
        )
        .unwrap();
    assert_eq!(shard.stats().history_evicted, 1);
    assert_accounting(&shard);

    // Redelivering A's original OPEN(0, TTL 600) must not resurrect A or evict B.
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 600, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 1);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 5), None);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 25), Some(2));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 500), None);
    assert_accounting(&shard);

    // Address: A opens (0, TTL 600), closes at 10, B (20..30) evicts A inside horizon.
    shard
        .apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 0, 600, false),
        )
        .unwrap();
    shard
        .apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrClose, addr_ev, 11, 0, 10, 600, true),
        )
        .unwrap();
    shard
        .apply_event(
            &o_b,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 12, 20, 20, 10, false),
        )
        .unwrap();
    assert_eq!(shard.stats().history_evicted, 2);
    shard.advance_time(31);
    assert!(!shard.is_address_monitored(1, ip6(204)));
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 0, 600, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert!(!shard.is_address_monitored(1, ip6(204)));
    assert_accounting(&shard);

    // Tombstones retire at horizon expiry and remaining keys clean up.
    shard.advance_time(910);
    assert_accounting(&shard);
    shard.advance_time(930);
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(204)));
    assert_accounting(&shard);
}

#[test]
fn single_owner_late_validity_shrink_counts_late_conflict() {
    let mut shard = OwnershipShard::new(ShardConfig {
        late_cutoff_secs: Some(150),
        ..ShardConfig::default()
    });
    let a = owner(b"agent-single", 1, b"", b"");
    let k1 = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(205), 80));
    let k2 = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(206), 80));
    let k3 = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(207), 80));

    // Single-owner insertion and renewal extension do not count as late conflicts.
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Open, k1, 1, 0, 0, 600, false))
        .unwrap();
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Renew, k1, 1, 0, 100, 700, false))
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 0);

    // Closing strictly after the cutoff does not count.
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Close, k1, 1, 0, 200, 600, true))
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 0);

    // Earlier close shrinking validity before the cutoff counts even with one owner.
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Close, k1, 1, 0, 100, 600, true))
        .unwrap();
    assert_eq!(shard.stats().late_conflicts, 1);

    // Omission snapshot shrinking single owner's validity before the cutoff counts.
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Open, k2, 2, 0, 0, 600, false))
        .unwrap();
    assert!(shard.begin_snapshot(b"agent-single", 100));
    assert_eq!(shard.complete_snapshot(b"agent-single"), 1);
    assert_eq!(shard.stats().late_conflicts, 2);

    // Omission snapshot after the cutoff does not count.
    shard
        .apply_event(&a, &socket_ev(LeaseOp::Open, k3, 3, 120, 120, 600, false))
        .unwrap();
    assert!(shard.begin_snapshot(b"agent-single", 200));
    assert_eq!(shard.complete_snapshot(b"agent-single"), 1);
    assert_eq!(shard.stats().late_conflicts, 2);
}

#[test]
fn close_ranked_below_retained_history_blocks_its_redelivered_open() {
    // Oracle: an explicit close is terminal regardless of arrival order
    // (design.md). With history_cap = 1, A's close ranks below the retained B
    // and is dropped; A's later OPEN must not then outrank and evict B.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(208), 8080);
    let sock_ev = EventKey::Endpoint(sock);
    let addr = AddrKey::new(1, ip6(209));
    let addr_ev = EventKey::Address(addr);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 900,
        ..ShardConfig::default()
    });
    shard.advance_time(0);

    shard
        .apply_event(
            &o_b,
            &socket_ev(LeaseOp::Open, sock_ev, 2, 20, 20, 10, false),
        )
        .unwrap();
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 10, 600, true)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().history_evicted, 1);
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 600, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 1);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 25), Some(2));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
    assert_accounting(&shard);

    shard
        .apply_event(
            &o_b,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 12, 20, 20, 10, false),
        )
        .unwrap();
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrClose, addr_ev, 11, 0, 10, 600, true)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().history_evicted, 2);
    shard.advance_time(31);
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 0, 600, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert!(!shard.is_address_monitored(1, ip6(209)));
    assert_accounting(&shard);

    shard.advance_time(1000);
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(209)));
    assert_accounting(&shard);
}

#[test]
fn omitted_lease_evicted_by_history_cap_keeps_its_omission_boundary() {
    // Oracle: a renewal observed before an omitting snapshot stays closed
    // (design.md). Evicting the omitted lease under history_cap = 1 must not
    // let that renewal return as a fresh lease that displaces B, even after
    // the lease's own finish + horizon (160) but before snapshot + horizon.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(210), 8080);
    let sock_ev = EventKey::Endpoint(sock);
    let addr = AddrKey::new(1, ip6(211));
    let addr_ev = EventKey::Address(addr);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);

    shard
        .apply_event(&o_a, &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false))
        .unwrap();
    shard
        .apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 0, 60, false),
        )
        .unwrap();
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-a", 70));
    assert_eq!(shard.complete_snapshot(b"agent-a"), 0);
    shard
        .apply_event(
            &o_b,
            &socket_ev(LeaseOp::Open, sock_ev, 2, 75, 75, 10, false),
        )
        .unwrap();
    shard
        .apply_event(
            &o_b,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 12, 75, 75, 10, false),
        )
        .unwrap();
    assert_eq!(shard.stats().history_evicted, 2);
    shard.advance_time(161);

    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false)
        ),
        Ok(true)
    );
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 50, 60, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 80), Some(2));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
    assert!(!shard.is_address_monitored(1, ip6(211)));
    assert_accounting(&shard);

    shard.advance_time(1000);
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(211)));
    assert_accounting(&shard);
}

#[test]
fn refused_omission_cap_closes_the_omitted_lease_in_place() {
    // Oracle: the configured byte ceiling, set to exactly what the shard uses
    // once the snapshot begins, so no omission cap fits. The renewal observed
    // before the snapshot must still not reactivate either lease.
    let o = owner(b"agent-full", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(212), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(213)));
    let prepare = |shard: &mut OwnershipShard| {
        shard.advance_time(0);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false)),
            Ok(true)
        );
        assert_eq!(
            shard.apply_event(
                &o,
                &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false)
            ),
            Ok(true)
        );
        shard.advance_time(61);
        assert!(shard.begin_snapshot(b"agent-full", 70));
    };
    let mut probe = OwnershipShard::new(budget_config(usize::MAX));
    prepare(&mut probe);
    let need = probe.memory_stats().total_allocated_bytes();

    let mut shard = OwnershipShard::new(budget_config(need));
    prepare(&mut shard);
    let refusals = shard.stats().budget_refusals_bound;
    assert_eq!(shard.complete_snapshot(b"agent-full"), 0);
    assert_eq!(shard.stats().budget_refusals_bound, refusals + 2);
    assert_eq!(shard.memory_stats().total_allocated_bytes(), need);

    assert_eq!(
        shard.apply_event(&o, &socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false)),
        Ok(true)
    );
    assert_eq!(
        shard.apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 30), Some(1));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), None);
    assert!(!shard.is_address_monitored(1, ip6(212)));
    assert!(!shard.is_address_monitored(1, ip6(213)));
    assert_accounting(&shard);

    // After the closed leases retire (60 + 900) the omission at 70 is still
    // inside its horizon (970), so the same delayed renewal stays refused.
    shard.advance_time(965);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(false), "{ev:?}");
    }
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), None);
    assert!(!shard.is_address_monitored(1, ip6(213)));
    assert_accounting(&shard);
}

#[test]
fn renewal_ending_exactly_at_the_omission_snapshot_stays_closed() {
    // Oracle: design.md keeps a renewal observed before an omitting snapshot
    // closed. Open [0, 60), omit at 70, renew from 10 with TTL 60 (ends at 70
    // exactly); a later renewal at 80 must not reactivate it.
    let o = owner(b"agent-eq", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(214), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(215)));
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false))
        .unwrap();
    shard
        .apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
        )
        .unwrap();
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-eq", 70));
    assert_eq!(shard.complete_snapshot(b"agent-eq"), 0);

    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 10, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 10, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert_eq!(shard.stats().snapshot_omitted_closed, 2);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 80, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 80, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), Some(1));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
    assert!(!shard.is_address_monitored(1, ip6(214)));
    assert!(!shard.is_address_monitored(1, ip6(215)));
    assert_accounting(&shard);
}

#[test]
fn omitted_lease_is_retained_until_its_snapshot_leaves_the_horizon() {
    // Oracle: design.md keeps a renewal observed before an omitting snapshot
    // closed. The lease's TTL history ends at 60 + 100, but the omission at 70
    // must still clamp a renewal delivered at 165.
    let o = owner(b"agent-ret", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(216), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(217)));
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    shard
        .apply_event(&o, &socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false))
        .unwrap();
    shard
        .apply_event(
            &o,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
        )
        .unwrap();
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-ret", 70));
    assert_eq!(shard.complete_snapshot(b"agent-ret"), 0);
    shard.advance_time(165);

    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert_eq!(shard.stats().snapshot_omitted_closed, 2);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), Some(1));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
    assert_accounting(&shard);

    shard.advance_time(1000);
    assert_eq!(shard.key_count(), 0);
    assert!(!shard.is_address_monitored(1, ip6(217)));
    assert_accounting(&shard);
}

#[test]
fn refused_rejected_close_tombstone_blocks_cap_replacement_by_open() {
    // Oracle: the configured byte ceiling, set to exactly what B uses, so A's
    // close cannot be recorded. An explicit close is terminal (design.md), so
    // A's redelivered OPEN must not replace B while that evidence is missing.
    let o = owner(b"agent-tight", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(218), 443);
    let cases = [
        (
            EventKey::Endpoint(sock),
            LeaseOp::Open,
            LeaseOp::Open,
            LeaseOp::Open,
        ),
        (
            EventKey::Address(AddrKey::new(1, ip6(219))),
            LeaseOp::AddrOpen,
            LeaseOp::AddrClose,
            LeaseOp::AddrOpen,
        ),
    ];
    for (key, open_b, close_a, open_a) in cases {
        let config = |max_bytes| ShardConfig {
            history_cap: 1,
            ..budget_config(max_bytes)
        };
        let prepare = |shard: &mut OwnershipShard| {
            shard.advance_time(0);
            assert_eq!(
                shard.apply_event(&o, &socket_ev(open_b, key, 2, 20, 20, 10, false)),
                Ok(true)
            );
        };
        let mut probe = OwnershipShard::new(config(usize::MAX));
        prepare(&mut probe);
        let need = probe.memory_stats().total_allocated_bytes();

        let mut shard = OwnershipShard::new(config(need));
        prepare(&mut shard);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(close_a, key, 1, 0, 10, 600, true)),
            Ok(false)
        );
        assert_eq!(
            shard.apply_event(&o, &socket_ev(open_a, key, 1, 0, 0, 600, false)),
            Ok(false),
            "{key:?}"
        );
        assert_eq!(shard.memory_stats().total_allocated_bytes(), need);
        if let EventKey::Endpoint(_) = key {
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 25), Some(1));
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
        } else {
            shard.advance_time(31);
            assert!(!shard.is_address_monitored(1, ip6(219)));
        }
        assert_accounting(&shard);
    }
}

#[test]
fn omitted_lease_evicted_after_its_ttl_horizon_keeps_its_omission_boundary() {
    // Oracle: design.md keeps a renewal observed before an omitting snapshot
    // closed. With horizon 20, A's TTL history ends at 80 but the omission at
    // 70 keeps it until 90, so evicting it at 81 must still keep the boundary.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(220), 8080);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(221)));
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 20,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 0, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o_a, &ev), Ok(true));
    }
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-a", 70));
    assert_eq!(shard.complete_snapshot(b"agent-a"), 0);
    shard.advance_time(81);
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 2, 81, 81, 10, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 12, 81, 81, 10, false),
    ] {
        assert_eq!(shard.apply_event(&o_b, &ev), Ok(true));
    }
    assert_eq!(shard.stats().history_evicted, 2);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 11, 0, 50, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o_a, &ev), Ok(true));
    }
    assert_eq!(shard.stats().stale_reopens_ignored, 2);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 85), Some(2));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
    shard.advance_time(92);
    assert!(!shard.is_address_monitored(1, ip6(221)));
    assert_accounting(&shard);
}

#[test]
fn pre_snapshot_events_extend_omitted_history_in_any_order() {
    // Oracle: design.md requires arrival-order independence. Open [0, 60),
    // omit at 70; a redelivered OPEN and a renewal at 50 (TTL 60) clamp to
    // the snapshot in either order, so the lease is valid through 70.
    let o = owner(b"agent-ord", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(222), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(223)));
    let open = [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
    ];
    let renew = [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ];
    for open_first in [true, false] {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        for ev in &open {
            assert_eq!(shard.apply_event(&o, ev), Ok(true));
        }
        shard.advance_time(61);
        assert!(shard.begin_snapshot(b"agent-ord", 70));
        assert_eq!(shard.complete_snapshot(b"agent-ord"), 0);
        let (first, second) = if open_first {
            (&open, &renew)
        } else {
            (&renew, &open)
        };
        for ev in first.iter().chain(second.iter()) {
            assert_eq!(shard.apply_event(&o, ev), Ok(true));
        }
        assert_eq!(
            found_pid(&shard, &LookupKey::Endpoint(sock), 65),
            Some(1),
            "open_first={open_first}"
        );
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 70), None);
        assert_eq!(shard.stats().snapshot_omitted_closed, 2);
        assert!(!shard.is_address_monitored(1, ip6(222)));
        assert!(!shard.is_address_monitored(1, ip6(223)));
        assert_accounting(&shard);
    }
}

#[test]
fn refused_close_evidence_blocks_stale_open_into_a_freed_history_slot() {
    // Oracle: the configured byte ceiling, set to exactly what B and C use,
    // so A's lower-ranked close cannot be recorded. After B retires, A's
    // redelivered OPEN must not take the freed slot while A's close would
    // still be inside the horizon (10 + 100).
    let o = owner(b"agent-slot", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(224), 443);
    let cases = [
        (EventKey::Endpoint(sock), LeaseOp::Open, LeaseOp::Close),
        (
            EventKey::Address(AddrKey::new(1, ip6(225))),
            LeaseOp::AddrOpen,
            LeaseOp::AddrClose,
        ),
    ];
    for (key, open_op, close_op) in cases {
        let config = |max_bytes| ShardConfig {
            history_cap: 2,
            horizon_secs: 100,
            ..budget_config(max_bytes)
        };
        let prepare = |shard: &mut OwnershipShard| {
            shard.advance_time(0);
            for ev in [
                socket_ev(open_op, key, 2, 0, 0, 30, false),
                socket_ev(open_op, key, 3, 1, 1, 29, false),
            ] {
                assert_eq!(shard.apply_event(&o, &ev), Ok(true));
            }
        };
        let mut probe = OwnershipShard::new(config(usize::MAX));
        prepare(&mut probe);
        let need = probe.memory_stats().total_allocated_bytes();

        let mut shard = OwnershipShard::new(config(need));
        prepare(&mut shard);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(close_op, key, 1, 0, 10, 600, true)),
            Ok(false)
        );
        assert_eq!(
            shard.apply_event(&o, &socket_ev(close_op, key, 2, 0, 5, 30, true)),
            Ok(true)
        );
        shard.advance_time(105);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(open_op, key, 1, 0, 0, 600, false)),
            Ok(false),
            "{key:?}"
        );
        if let EventKey::Endpoint(_) = key {
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 200), None);
        } else {
            assert!(!shard.is_address_monitored(1, ip6(225)));
        }
        assert_accounting(&shard);
    }
}

#[test]
fn overwritten_tombstone_still_blocks_its_stale_open() {
    // Oracle: an explicit close is terminal (design.md). With history_cap 1,
    // evicting A then B overwrites A's tombstone; A's redelivered OPEN must
    // not then evict C. A lease first seen after A's close is unaffected.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let o_c = owner(b"agent-c", 3, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(226), 443);
    let cases = [
        (EventKey::Endpoint(sock), LeaseOp::Open, LeaseOp::Close),
        (
            EventKey::Address(AddrKey::new(1, ip6(227))),
            LeaseOp::AddrOpen,
            LeaseOp::AddrClose,
        ),
    ];
    for (key, open_op, close_op) in cases {
        let mut shard = OwnershipShard::new(ShardConfig {
            history_cap: 1,
            horizon_secs: 900,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        for (o, ev) in [
            (&o_a, socket_ev(open_op, key, 1, 0, 0, 600, false)),
            (&o_a, socket_ev(close_op, key, 1, 0, 10, 600, true)),
            (&o_b, socket_ev(open_op, key, 2, 20, 20, 600, false)),
            (&o_b, socket_ev(close_op, key, 2, 20, 30, 600, true)),
            (&o_c, socket_ev(open_op, key, 3, 40, 40, 10, false)),
        ] {
            assert_eq!(shard.apply_event(o, &ev), Ok(true), "{ev:?}");
        }
        assert_eq!(shard.stats().history_evicted, 2);
        assert_eq!(
            shard.apply_event(&o_a, &socket_ev(open_op, key, 1, 0, 0, 600, false)),
            Ok(false),
            "{key:?}"
        );
        if let EventKey::Endpoint(_) = key {
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 45), Some(3));
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), None);
            let other = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(228), 443));
            assert_eq!(
                shard.apply_event(&o_a, &socket_ev(open_op, other, 9, 50, 50, 60, false)),
                Ok(true)
            );
        } else {
            shard.advance_time(51);
            assert!(!shard.is_address_monitored(1, ip6(227)));
        }
        assert_accounting(&shard);
    }
}

fn omitted_shard(agent: &'static [u8], o: &OwnerInput<'_>, events: &[WireEvent]) -> OwnershipShard {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    for ev in events {
        assert_eq!(shard.apply_event(o, ev), Ok(true));
    }
    shard.advance_time(61);
    assert!(shard.begin_snapshot(agent, 70));
    assert_eq!(shard.complete_snapshot(agent), 0);
    shard
}

#[test]
fn post_snapshot_renewal_never_reopens_an_omitted_lease_in_any_order() {
    // Oracle: design.md requires arrival-order independence and keeps an
    // omitted lease closed at the snapshot. Open [0, 60), omit at 70; renewals
    // at 80 and 50 (TTL 60) end validity at 70 in both orders.
    let o = owner(b"agent-post", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(229), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(230)));
    let renew = |last_seen| {
        [
            socket_ev(LeaseOp::Renew, sock_ev, 1, 0, last_seen, 60, false),
            socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, last_seen, 60, false),
        ]
    };
    for order in [[80, 50], [50, 80]] {
        let mut shard = omitted_shard(
            b"agent-post",
            &o,
            &[
                socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
                socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
            ],
        );
        for last_seen in order {
            for ev in renew(last_seen) {
                assert_eq!(shard.apply_event(&o, &ev), Ok(true));
            }
        }
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), Some(1));
        assert_eq!(
            found_pid(&shard, &LookupKey::Endpoint(sock), 75),
            None,
            "{order:?}"
        );
        assert!(!shard.is_address_monitored(1, ip6(230)), "{order:?}");
        assert_accounting(&shard);
    }
}

#[test]
fn earlier_close_tightens_the_omission_boundary() {
    // Oracle: an explicit close is terminal and only an earlier close shortens
    // validity (design.md). OPEN [0, 60), omit at 70, redelivered OPEN, CLOSE
    // at 65, then a renewal at 50 (TTL 60): validity ends at 65, not 70.
    let o = owner(b"agent-close", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(231), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(232)));
    let open = [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
    ];
    let mut shard = omitted_shard(b"agent-close", &o, &open);
    for ev in open.iter().copied().chain([
        socket_ev(LeaseOp::Close, sock_ev, 1, 0, 65, 60, true),
        socket_ev(LeaseOp::AddrClose, addr_ev, 2, 0, 65, 60, true),
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ]) {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true), "{ev:?}");
    }
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 64), Some(1));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), None);
    assert!(!shard.is_address_monitored(1, ip6(232)));
    assert_accounting(&shard);
}

#[test]
fn earlier_snapshot_reporting_an_omitted_lease_does_not_close_it() {
    // Oracle: a SNAPSHOT closes only leases it omits (design.md). Replaying an
    // earlier snapshot at 50 that reports the lease must keep validity
    // through the later omission at 70.
    let o = owner(b"agent-rep", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(233), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(234)));
    let closed_sock = EndpointKey::new(1, 6, ip6(240), 443);
    let closed_ev = EventKey::Endpoint(closed_sock);
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
        socket_ev(LeaseOp::Open, closed_ev, 3, 0, 0, 600, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-rep", 70));
    assert_eq!(shard.complete_snapshot(b"agent-rep"), 1);
    assert!(shard.begin_snapshot(b"agent-rep", 50));
    for ev in [
        socket_ev(LeaseOp::Snapshot, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::Snapshot, addr_ev, 2, 0, 50, 60, false),
        socket_ev(LeaseOp::Snapshot, closed_ev, 3, 0, 50, 600, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert_eq!(shard.complete_snapshot(b"agent-rep"), 0);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), Some(1));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 70), None);

    // Reporting an explicitly closed lease in an earlier snapshot keeps it too.
    let close = socket_ev(LeaseOp::Close, closed_ev, 3, 0, 70, 600, true);
    assert_eq!(shard.apply_event(&o, &close), Ok(true));
    assert!(shard.begin_snapshot(b"agent-rep", 55));
    for ev in [
        socket_ev(LeaseOp::Snapshot, sock_ev, 1, 0, 55, 60, false),
        socket_ev(LeaseOp::Snapshot, addr_ev, 2, 0, 55, 60, false),
        socket_ev(LeaseOp::Snapshot, closed_ev, 3, 0, 55, 600, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert_eq!(shard.complete_snapshot(b"agent-rep"), 0);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), Some(1));
    assert_eq!(
        found_pid(&shard, &LookupKey::Endpoint(closed_sock), 65),
        Some(1)
    );
    assert!(!shard.is_address_monitored(1, ip6(234)));
    assert_accounting(&shard);
}

#[test]
fn address_omitted_at_its_exact_finish_keeps_an_eviction_tombstone() {
    // Oracle: design.md keeps a renewal observed before an omitting snapshot
    // closed. A snapshot dated exactly at the TTL finish (60) still omits the
    // lease, so its delayed renewal must not displace B after eviction.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let addr = AddrKey::new(1, ip6(235));
    let addr_ev = EventKey::Address(addr);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 1, 0, 0, 60, false)
        ),
        Ok(true)
    );
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-a", 60));
    assert_eq!(shard.complete_snapshot(b"agent-a"), 0);
    assert_eq!(
        shard.apply_event(
            &o_b,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 65, 65, 10, false)
        ),
        Ok(true)
    );
    shard.advance_time(76);
    assert_eq!(
        shard.apply_event(
            &o_a,
            &socket_ev(LeaseOp::AddrOpen, addr_ev, 1, 0, 50, 60, false)
        ),
        Ok(true)
    );
    assert_eq!(shard.stats().stale_reopens_ignored, 1);
    assert!(!shard.is_address_monitored(1, ip6(235)));
    assert_accounting(&shard);
}

#[test]
fn tombstone_discarded_with_its_key_still_blocks_stale_open() {
    // Oracle: an explicit close is terminal for the whole horizon
    // (design.md). A's lower-ranked close at 40 is kept as a tombstone; when
    // B retires at 110 the key goes away, but A's OPEN must stay refused
    // until A's close leaves the horizon (140).
    let o = owner(b"agent-key", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(236), 443);
    let cases = [
        (EventKey::Endpoint(sock), LeaseOp::Open, LeaseOp::Close),
        (
            EventKey::Address(AddrKey::new(1, ip6(237))),
            LeaseOp::AddrOpen,
            LeaseOp::AddrClose,
        ),
    ];
    for (key, open_op, close_op) in cases {
        let mut shard = OwnershipShard::new(ShardConfig {
            history_cap: 1,
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        for ev in [
            socket_ev(open_op, key, 2, 0, 0, 600, false),
            socket_ev(close_op, key, 1, 0, 40, 600, true),
            socket_ev(close_op, key, 2, 0, 10, 600, true),
        ] {
            assert_eq!(shard.apply_event(&o, &ev), Ok(true), "{ev:?}");
        }
        shard.advance_time(111);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(open_op, key, 1, 0, 0, 600, false)),
            Ok(false),
            "{key:?}"
        );
        if let EventKey::Endpoint(_) = key {
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 200), None);
        } else {
            assert!(!shard.is_address_monitored(1, ip6(237)));
        }
        assert_accounting(&shard);
    }
}

#[test]
fn refused_higher_ranked_close_still_blocks_stale_open() {
    // Oracle: the configured byte ceiling, set to exactly what closed B uses,
    // so A's close at 40 (which would evict B) is refused. A's OPEN must stay
    // refused after B retires until A's close leaves the horizon (140).
    let o = owner(b"agent-hi", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(238), 443);
    let cases = [
        (EventKey::Endpoint(sock), LeaseOp::Open, LeaseOp::Close),
        (
            EventKey::Address(AddrKey::new(1, ip6(239))),
            LeaseOp::AddrOpen,
            LeaseOp::AddrClose,
        ),
    ];
    for (key, open_op, close_op) in cases {
        let config = |max_bytes| ShardConfig {
            history_cap: 1,
            horizon_secs: 100,
            ..budget_config(max_bytes)
        };
        let prepare = |shard: &mut OwnershipShard| {
            shard.advance_time(0);
            for ev in [
                socket_ev(open_op, key, 2, 0, 0, 600, false),
                socket_ev(close_op, key, 2, 0, 10, 600, true),
            ] {
                assert_eq!(shard.apply_event(&o, &ev), Ok(true));
            }
        };
        let mut probe = OwnershipShard::new(config(usize::MAX));
        prepare(&mut probe);
        let need = probe.memory_stats().total_allocated_bytes();

        let mut shard = OwnershipShard::new(config(need));
        prepare(&mut shard);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(close_op, key, 1, 0, 40, 600, true)),
            Ok(false)
        );
        shard.advance_time(111);
        assert_eq!(
            shard.apply_event(&o, &socket_ev(open_op, key, 1, 0, 0, 600, false)),
            Ok(false),
            "{key:?}"
        );
        if let EventKey::Endpoint(_) = key {
            assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 200), None);
        } else {
            assert!(!shard.is_address_monitored(1, ip6(239)));
        }
        assert_accounting(&shard);
    }
}

#[test]
fn expired_omitted_lease_is_ranked_by_its_validity_for_history_cap() {
    // Oracle: history_cap keeps the leases with the latest validity. A was
    // valid until 60 (omitted at 70); B, valid over [61, 66), is newer
    // validity and must displace A, while A's omission still clamps A.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(241), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(242)));
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o_a, &ev), Ok(true));
    }
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-a", 70));
    assert_eq!(shard.complete_snapshot(b"agent-a"), 0);
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 3, 61, 61, 5, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 4, 61, 61, 5, false),
    ] {
        assert_eq!(shard.apply_event(&o_b, &ev), Ok(true));
    }
    assert_eq!(shard.stats().history_evicted, 2);
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 63), Some(2));
    assert!(shard.is_address_monitored(1, ip6(242)));

    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o_a, &ev), Ok(true));
    }
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 63), Some(2));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 68), None);
    assert!(shard.is_address_monitored(1, ip6(242)));
    assert_accounting(&shard);
}

#[test]
fn earlier_omission_bound_retires_history_at_its_own_horizon() {
    // Oracle: history is kept for horizon_secs (100) past the lease's terminal
    // boundary. Omitted at 70 before it expired, then an earlier snapshot or
    // close at 65 makes the boundary 65: kept at 164, gone at 165, not 170.
    let o = owner(b"agent-early", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(243), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(244)));
    for by_snapshot in [true, false] {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        for ev in [
            socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
            socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
        ] {
            assert_eq!(shard.apply_event(&o, &ev), Ok(true));
        }
        assert!(shard.begin_snapshot(b"agent-early", 70));
        shard.complete_snapshot(b"agent-early");
        shard.advance_time(61);
        if by_snapshot {
            assert!(shard.begin_snapshot(b"agent-early", 65));
            shard.complete_snapshot(b"agent-early");
        } else {
            for ev in [
                socket_ev(LeaseOp::Close, sock_ev, 1, 0, 65, 60, true),
                socket_ev(LeaseOp::AddrClose, addr_ev, 2, 0, 65, 60, true),
            ] {
                assert_eq!(shard.apply_event(&o, &ev), Ok(true));
            }
        }
        shard.advance_time(164);
        assert_eq!(shard.key_count(), 1, "by_snapshot={by_snapshot}");
        let retained = shard.memory_stats().addr_presence_bytes;
        shard.advance_time(165);
        assert_eq!(shard.key_count(), 0, "by_snapshot={by_snapshot}");
        assert!(
            shard.memory_stats().addr_presence_bytes < retained,
            "by_snapshot={by_snapshot}"
        );
        assert_accounting(&shard);
    }
}

#[test]
fn post_expiry_close_bounds_pre_close_renewals_in_any_order() {
    // Oracle: design.md requires arrival-order independence, and a close at
    // 65 ends validity at 65. OPEN [0, 60) expires; CLOSE(65), an omitting
    // snapshot at 70 and a renewal at 50 (TTL 60) give validity through 65
    // in either order, with history kept until 65 + 100.
    let o = owner(b"agent-late", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(245), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(246)));
    let close = [
        socket_ev(LeaseOp::Close, sock_ev, 1, 0, 65, 60, true),
        socket_ev(LeaseOp::AddrClose, addr_ev, 2, 0, 65, 60, true),
    ];
    let renew = [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ];
    for close_first in [true, false] {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        for ev in [
            socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
            socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
        ] {
            assert_eq!(shard.apply_event(&o, &ev), Ok(true));
        }
        shard.advance_time(61);
        let (first, second) = if close_first {
            (&close, &renew)
        } else {
            (&renew, &close)
        };
        for ev in first {
            assert_eq!(shard.apply_event(&o, ev), Ok(true));
        }
        assert!(shard.begin_snapshot(b"agent-late", 70));
        shard.complete_snapshot(b"agent-late");
        for ev in second {
            assert_eq!(shard.apply_event(&o, ev), Ok(true));
        }
        assert_eq!(
            found_pid(&shard, &LookupKey::Endpoint(sock), 64),
            Some(1),
            "close_first={close_first}"
        );
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), None);
        assert!(!shard.is_address_monitored(1, ip6(246)));
        assert_accounting(&shard);

        shard.advance_time(164);
        assert_eq!(shard.key_count(), 1, "close_first={close_first}");
        let retained = shard.memory_stats().addr_presence_bytes;
        shard.advance_time(165);
        assert_eq!(shard.key_count(), 0, "close_first={close_first}");
        assert!(
            shard.memory_stats().addr_presence_bytes < retained,
            "close_first={close_first}"
        );
        assert_accounting(&shard);
    }
}

#[test]
fn lease_delivered_after_its_finish_arrives_expired() {
    // Oracle: a lease is active only before its finish. OPEN(0, TTL 60)
    // delivered at 100 records history [0, 60) but never marks presence, and
    // that history is kept for horizon_secs (100) past 60.
    let o = owner(b"agent-tardy", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(247), 443);
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(100);
    for ev in [
        socket_ev(LeaseOp::Open, EventKey::Endpoint(sock), 1, 0, 0, 60, false),
        socket_ev(
            LeaseOp::AddrOpen,
            EventKey::Address(AddrKey::new(1, ip6(248))),
            2,
            0,
            0,
            60,
            false,
        ),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert!(!shard.is_address_monitored(1, ip6(247)));
    assert!(!shard.is_address_monitored(1, ip6(248)));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 30), Some(1));
    assert_accounting(&shard);

    shard.advance_time(159);
    assert_eq!(shard.key_count(), 1);
    let retained = shard.memory_stats().addr_presence_bytes;
    shard.advance_time(160);
    assert_eq!(shard.key_count(), 0);
    assert!(shard.memory_stats().addr_presence_bytes < retained);
    assert_accounting(&shard);
}

#[test]
fn snapshot_completion_keeps_its_session_charged_while_recording_omissions() {
    // Oracle: the configured byte ceiling, set to exactly what the shard uses
    // with a snapshot session reporting 64 active leases still open. Its seen
    // set stays live while the omission is recorded, so there is no room for
    // an omission cap: the omitted lease ends at its known finish (60) and a
    // renewal observed at 50 (TTL 60) cannot extend it to the snapshot (70).
    let o = owner(b"agent-peak", 1, b"", b"");
    let omitted = EndpointKey::new(1, 6, ip6(249), 443);
    let omitted_ev = EventKey::Endpoint(omitted);
    let prepare = |shard: &mut OwnershipShard| {
        shard.advance_time(0);
        let open = socket_ev(LeaseOp::Open, omitted_ev, 1, 0, 0, 60, false);
        assert_eq!(shard.apply_event(&o, &open), Ok(true));
        for port in 0..64u16 {
            let key = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(250), 1000 + port));
            assert_eq!(
                shard.apply_event(
                    &o,
                    &socket_ev(LeaseOp::Open, key, 100 + port as u64, 0, 0, 600, false)
                ),
                Ok(true)
            );
        }
        shard.advance_time(61);
        assert!(shard.begin_snapshot(b"agent-peak", 70));
        for port in 0..64u16 {
            let key = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(250), 1000 + port));
            assert_eq!(
                shard.apply_event(
                    &o,
                    &socket_ev(LeaseOp::Snapshot, key, 100 + port as u64, 0, 70, 600, false)
                ),
                Ok(true)
            );
        }
    };
    let mut probe = OwnershipShard::new(budget_config(usize::MAX));
    prepare(&mut probe);
    let max_bytes = probe.memory_stats().total_allocated_bytes();

    let mut shard = OwnershipShard::new(budget_config(max_bytes));
    prepare(&mut shard);
    assert_eq!(shard.memory_stats().total_allocated_bytes(), max_bytes);
    let refusals = shard.stats().budget_refusals_bound;
    assert_eq!(shard.complete_snapshot(b"agent-peak"), 0);
    assert_eq!(shard.stats().budget_refusals_bound, refusals + 1);
    assert!(shard.memory_stats().total_allocated_bytes() <= max_bytes);

    let renew = socket_ev(LeaseOp::Renew, omitted_ev, 1, 0, 50, 60, false);
    assert_eq!(shard.apply_event(&o, &renew), Ok(true));
    let lookup = LookupKey::Endpoint(omitted);
    assert_eq!(found_pid(&shard, &lookup, 55), Some(1));
    assert_eq!(found_pid(&shard, &lookup, 65), None);
    assert_accounting(&shard);
}

#[test]
fn future_skewed_event_keeps_terminal_evidence_live_at_the_clock() {
    // Oracle: terminal evidence lives horizon_secs (100) past its close, by the
    // shard clock. At clock 109, A closed at 10 is evidence until 110, so B
    // observed slightly ahead at 111 must not discard it, and A's redelivered
    // OPEN (TTL 600) must not displace B or extend past it.
    let o_a = owner(b"agent-a", 1, b"", b"");
    let o_b = owner(b"agent-b", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(251), 443);
    let cases = [
        (EventKey::Endpoint(sock), LeaseOp::Open, LeaseOp::Close),
        (
            EventKey::Address(AddrKey::new(1, ip6(252))),
            LeaseOp::AddrOpen,
            LeaseOp::AddrClose,
        ),
    ];
    for (key, open_op, close_op) in cases {
        let mut shard = OwnershipShard::new(ShardConfig {
            history_cap: 1,
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        for ev in [
            socket_ev(open_op, key, 1, 0, 0, 600, false),
            socket_ev(close_op, key, 1, 0, 10, 600, true),
        ] {
            assert_eq!(shard.apply_event(&o_a, &ev), Ok(true));
        }
        shard.advance_time(109);
        let open_b = socket_ev(open_op, key, 2, 111, 111, 10, false);
        assert_eq!(shard.apply_event(&o_b, &open_b), Ok(true));
        let _ = shard.apply_event(&o_a, &socket_ev(open_op, key, 1, 0, 0, 600, false));
        shard.advance_time(125);
        if let EventKey::Endpoint(_) = key {
            let lookup = LookupKey::Endpoint(sock);
            assert_eq!(found_pid(&shard, &lookup, 115), Some(2));
            assert_eq!(found_pid(&shard, &lookup, 200), None);
        } else {
            assert!(!shard.is_address_monitored(1, ip6(252)));
        }
        assert_accounting(&shard);
    }
}

#[test]
fn clamped_enrichment_keeps_the_newest_owner_and_remote_in_any_order() {
    // Oracle: owner enrichment and remote changes apply only from the newer
    // event (update_lease contract). Omitted at 70, OPENs observed at 50 and
    // 20 (same TTL) both clamp to 70; the one observed at 50 must win.
    let o = owner(b"agent-enr", 1, b"", b"");
    let o_new = owner(b"agent-enr", 1, b"ctr-new", b"wl-new");
    let o_old = owner(b"agent-enr", 1, b"ctr-old", b"wl-old");
    let sock = EndpointKey::new(1, 6, ip6(253), 443);
    let key = EventKey::Endpoint(sock);
    let r_new = RemoteEndpoint {
        ip: ip6(254),
        port: 443,
    };
    let r_old = RemoteEndpoint {
        ip: ip6(255),
        port: 8443,
    };
    let mut newer = socket_ev(LeaseOp::Open, key, 1, 0, 50, 60, false);
    newer.remote = Some(r_new);
    let mut older = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    older.remote = Some(r_old);
    for newer_first in [true, false] {
        let mut shard = omitted_shard(
            b"agent-enr",
            &o,
            &[socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false)],
        );
        let order = if newer_first {
            [(&o_new, &newer), (&o_old, &older)]
        } else {
            [(&o_old, &older), (&o_new, &newer)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 65, 0) {
            LookupOutcome::Found {
                owner_id, remote, ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-new",
                    "newer_first={newer_first}"
                );
                assert_eq!(remote, Some(r_new), "newer_first={newer_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 70), None);
        assert_accounting(&shard);
    }
}

#[test]
fn replay_pruning_keeps_the_omission_of_a_pruned_lease() {
    // Oracle: design.md clamps a renewal observed before an omitting snapshot
    // to the snapshot. Replaying with prune_before = 65 drops OPEN [0, 60),
    // yet the empty snapshot at 70 still omitted it, so a delayed renewal at
    // 50 (TTL 60) ends validity at 70 exactly as the live sequence does.
    let o = owner(b"agent-replay", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(160), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(161)));
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        prune_before: Some(65),
        ..ShardConfig::default()
    });
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert!(shard.begin_snapshot(b"agent-replay", 70));
    assert_eq!(shard.complete_snapshot(b"agent-replay"), 0);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    let lookup = LookupKey::Endpoint(sock);
    assert_eq!(found_pid(&shard, &lookup, 65), Some(1));
    assert_eq!(found_pid(&shard, &lookup, 70), None);
    assert!(!shard.is_address_monitored(1, ip6(160)));
    assert!(!shard.is_address_monitored(1, ip6(161)));

    // A lease the agent first saw after the snapshot is unaffected.
    let later = EndpointKey::new(1, 6, ip6(162), 443);
    let fresh = socket_ev(
        LeaseOp::Open,
        EventKey::Endpoint(later),
        3,
        80,
        80,
        60,
        false,
    );
    assert_eq!(shard.apply_event(&o, &fresh), Ok(true));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(later), 130), Some(1));
    assert_accounting(&shard);
}

#[test]
fn plain_renewal_does_not_block_older_clamped_enrichment() {
    // Oracle: only an event carrying owner or remote metadata can enrich a
    // lease (update_lease contract). Omitted at 70, a plain renewal at 50 and
    // an enriched OPEN at 20 (same TTL) both clamp to 70; the OPEN's owner
    // and remote apply whichever arrives first.
    let o = owner(b"agent-ren", 1, b"", b"");
    let o_enriched = owner(b"agent-ren", 1, b"ctr-enriched", b"wl-enriched");
    let sock = EndpointKey::new(1, 6, ip6(163), 443);
    let key = EventKey::Endpoint(sock);
    let remote = RemoteEndpoint {
        ip: ip6(164),
        port: 443,
    };
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 50, 60, false);
    let mut open = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    open.remote = Some(remote);
    for renew_first in [true, false] {
        let mut shard = omitted_shard(
            b"agent-ren",
            &o,
            &[socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false)],
        );
        let order = if renew_first {
            [(&o, &renew), (&o_enriched, &open)]
        } else {
            [(&o_enriched, &open), (&o, &renew)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 65, 0) {
            LookupOutcome::Found {
                owner_id,
                remote: found,
                ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-enriched",
                    "renew_first={renew_first}"
                );
                assert_eq!(found, Some(remote), "renew_first={renew_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_accounting(&shard);
    }
}

#[test]
fn redelivered_snapshot_member_under_a_full_budget_keeps_the_snapshot_complete() {
    // Oracle: the configured byte ceiling, set to exactly what the shard uses
    // once three members are recorded. Redelivering a recorded member adds
    // nothing, so it must not mark the snapshot incomplete, and the fourth,
    // omitted lease must still close at the snapshot (100).
    let o = owner(b"agent-dup", 1, b"", b"");
    for address in [false, true] {
        let key_of = |n: u8| {
            if address {
                EventKey::Address(AddrKey::new(1, ip6(170 + n)))
            } else {
                EventKey::Endpoint(EndpointKey::new(1, 6, ip6(165), 2000 + n as u16))
            }
        };
        let open_op = if address {
            LeaseOp::AddrOpen
        } else {
            LeaseOp::Open
        };
        let prepare = |shard: &mut OwnershipShard| {
            shard.advance_time(0);
            for n in 0..4u8 {
                let ev = socket_ev(open_op, key_of(n), 10 + n as u64, 0, 0, 600, false);
                assert_eq!(shard.apply_event(&o, &ev), Ok(true));
            }
            assert!(shard.begin_snapshot(b"agent-dup", 100));
            for n in 0..3u8 {
                let ev = socket_ev(
                    LeaseOp::Snapshot,
                    key_of(n),
                    10 + n as u64,
                    0,
                    100,
                    600,
                    false,
                );
                assert_eq!(shard.apply_event(&o, &ev), Ok(true));
            }
        };
        let mut probe = OwnershipShard::new(budget_config(usize::MAX));
        prepare(&mut probe);
        let max_bytes = probe.memory_stats().total_allocated_bytes();

        let mut shard = OwnershipShard::new(budget_config(max_bytes));
        prepare(&mut shard);
        let again = socket_ev(LeaseOp::Snapshot, key_of(1), 11, 0, 100, 600, false);
        assert_eq!(shard.apply_event(&o, &again), Ok(true), "{:?}", key_of(1));
        assert_eq!(shard.complete_snapshot(b"agent-dup"), 1, "{:?}", key_of(1));
        assert_eq!(shard.stats().incomplete_snapshots, 0);
        match key_of(3) {
            EventKey::Endpoint(k) => {
                assert_eq!(found_pid(&shard, &LookupKey::Endpoint(k), 50), Some(1));
                assert_eq!(found_pid(&shard, &LookupKey::Endpoint(k), 150), None);
            }
            _ => assert!(!shard.is_address_monitored(1, ip6(173))),
        }
        assert_accounting(&shard);
    }
}

fn pruned_replay_shard(agent: &'static [u8], snapshots: &[i64]) -> OwnershipShard {
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        prune_before: Some(65),
        ..ShardConfig::default()
    });
    for &at in snapshots {
        assert!(shard.begin_snapshot(agent, at));
        assert_eq!(shard.complete_snapshot(agent), 0);
    }
    shard
}

#[test]
fn replay_clamps_a_pruned_lease_to_its_earliest_omitting_snapshot() {
    // Oracle: design.md lets the earliest terminal boundary win. The OPEN
    // [0, 60) is pruned; empty snapshots at 70 and 90 both omit it, so a
    // delayed renewal at 50 (TTL 60) ends at 70, not 90.
    let o = owner(b"agent-two", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(180), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(181)));
    let mut shard = pruned_replay_shard(b"agent-two", &[70, 90]);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 50, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 50, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    let lookup = LookupKey::Endpoint(sock);
    assert_eq!(found_pid(&shard, &lookup, 65), Some(1));
    assert_eq!(found_pid(&shard, &lookup, 80), None);
    assert!(!shard.is_address_monitored(1, ip6(181)));
    assert_accounting(&shard);
}

#[test]
fn earlier_snapshot_reporting_a_fresh_lease_keeps_it_through_a_later_omission() {
    // Oracle: a SNAPSHOT closes only leases it omits (design.md). A later
    // snapshot at 70 omitted the lease, so it ends at 70; replaying an
    // earlier snapshot at 50 that reports it must not shorten it to 50.
    let o = owner(b"agent-early-rep", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(182), 443);
    let mut shard = pruned_replay_shard(b"agent-early-rep", &[70]);
    assert!(shard.begin_snapshot(b"agent-early-rep", 50));
    let sock_ev = EventKey::Endpoint(sock);
    let member = socket_ev(LeaseOp::Snapshot, sock_ev, 1, 0, 50, 60, false);
    assert_eq!(shard.apply_event(&o, &member), Ok(true));
    assert_eq!(shard.complete_snapshot(b"agent-early-rep"), 0);
    let lookup = LookupKey::Endpoint(sock);
    assert_eq!(found_pid(&shard, &lookup, 60), Some(1));
    assert_eq!(found_pid(&shard, &lookup, 70), None);
    assert_accounting(&shard);
}

#[test]
fn lease_omitted_before_arrival_never_exceeds_the_byte_budget() {
    // Oracle: the configured byte ceiling. After an empty snapshot at 70 and
    // a clock at 70, an unseen lease ending at 60 needs an omission bound;
    // for every ceiling up to its full cost the shard stays within it.
    let o = owner(b"agent-tight-cap", 1, b"", b"");
    let cases = [
        EventKey::Endpoint(EndpointKey::new(1, 6, ip6(183), 443)),
        EventKey::Address(AddrKey::new(1, ip6(184))),
    ];
    for key in cases {
        let op = if let EventKey::Address(_) = key {
            LeaseOp::AddrOpen
        } else {
            LeaseOp::Open
        };
        let ev = socket_ev(op, key, 1, 0, 0, 60, false);
        let prepare = |shard: &mut OwnershipShard| {
            shard.advance_time(0);
            assert!(shard.begin_snapshot(b"agent-tight-cap", 70));
            assert_eq!(shard.complete_snapshot(b"agent-tight-cap"), 0);
            shard.advance_time(70);
        };
        let mut probe = OwnershipShard::new(budget_config(usize::MAX));
        prepare(&mut probe);
        let before = probe.memory_stats().total_allocated_bytes();
        assert_eq!(probe.apply_event(&o, &ev), Ok(true));
        let after = probe.memory_stats().total_allocated_bytes();
        for max_bytes in before..=after {
            let mut shard = OwnershipShard::new(budget_config(max_bytes));
            prepare(&mut shard);
            let result = shard.apply_event(&o, &ev);
            assert!(
                shard.memory_stats().total_allocated_bytes() <= max_bytes,
                "{key:?} max_bytes={max_bytes} {result:?}"
            );
            if max_bytes == after {
                assert_eq!(result, Ok(true));
            }
            assert_accounting(&shard);
        }
    }
}

#[test]
fn clamped_fresh_renewal_accepts_older_enrichment_in_any_order() {
    // Oracle: only an event carrying owner or remote metadata can enrich a
    // lease (update_lease contract), as in the live sequence. With the OPEN
    // [0, 60) pruned and an empty snapshot at 70, a plain renewal at 50 and
    // an enriched OPEN at 20 leave the OPEN's owner and remote either way.
    let o = owner(b"agent-cl", 1, b"", b"");
    let o_enriched = owner(b"agent-cl", 1, b"ctr-enriched", b"wl-enriched");
    let sock = EndpointKey::new(1, 6, ip6(185), 443);
    let key = EventKey::Endpoint(sock);
    let remote = RemoteEndpoint {
        ip: ip6(186),
        port: 443,
    };
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 50, 60, false);
    let mut open = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    open.remote = Some(remote);
    for renew_first in [true, false] {
        let mut shard = pruned_replay_shard(b"agent-cl", &[70]);
        let order = if renew_first {
            [(&o, &renew), (&o_enriched, &open)]
        } else {
            [(&o_enriched, &open), (&o, &renew)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 65, 0) {
            LookupOutcome::Found {
                owner_id,
                remote: found,
                ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-enriched",
                    "renew_first={renew_first}"
                );
                assert_eq!(found, Some(remote), "renew_first={renew_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 70), None);
        assert_accounting(&shard);
    }
}

#[test]
fn close_of_an_unseen_lease_ends_at_its_earlier_omitting_snapshot() {
    // Oracle: design.md lets the earliest terminal boundary win, whatever the
    // arrival order. An empty snapshot at 70 omitted a lease first seen at 0,
    // so its later-delivered CLOSE at 100 ends validity at 70, and history is
    // kept until 70 + 100.
    let o = owner(b"agent-late-close", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(187), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(188)));
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    assert!(shard.begin_snapshot(b"agent-late-close", 70));
    assert_eq!(shard.complete_snapshot(b"agent-late-close"), 0);
    for ev in [
        socket_ev(LeaseOp::Close, sock_ev, 1, 0, 100, 60, true),
        socket_ev(LeaseOp::AddrClose, addr_ev, 2, 0, 100, 60, true),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    let lookup = LookupKey::Endpoint(sock);
    assert_eq!(found_pid(&shard, &lookup, 65), Some(1));
    assert_eq!(found_pid(&shard, &lookup, 80), None);
    assert_accounting(&shard);

    shard.advance_time(169);
    assert_eq!(shard.key_count(), 1);
    let retained = shard.memory_stats().addr_presence_bytes;
    shard.advance_time(170);
    assert_eq!(shard.key_count(), 0);
    assert!(shard.memory_stats().addr_presence_bytes < retained);
    assert_accounting(&shard);
}

#[test]
fn fresh_renewal_ending_exactly_at_its_omitting_snapshot_is_closed() {
    // Oracle: the retained-lease sequence (renewal_ending_exactly_at_the_
    // omission_snapshot_stays_closed): a renewal at 10 (TTL 60) ending exactly
    // at the omitting snapshot (70) is closed there, never active.
    let o = owner(b"agent-fresh-eq", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(189), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(190)));
    let mut shard = pruned_replay_shard(b"agent-fresh-eq", &[70]);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 10, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 10, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(sock), 65, 0),
        LookupOutcome::Found { closed: true, .. }
    ));
    assert!(!shard.is_address_monitored(1, ip6(189)));
    assert!(!shard.is_address_monitored(1, ip6(190)));
    assert_accounting(&shard);
}

#[test]
fn expired_snapshot_times_never_lock_out_later_snapshots() {
    // Oracle: the configured byte ceiling, set to exactly what four completed
    // snapshots use. Once all four leave the horizon (100), a new snapshot
    // needs no more room than they did and must still be admitted.
    let config = |max_bytes| ShardConfig {
        horizon_secs: 100,
        max_bytes,
        bound_reserve_bps: 0,
        ..ShardConfig::default()
    };
    let prepare = |shard: &mut OwnershipShard| {
        shard.advance_time(0);
        for at in [10, 20, 30, 40] {
            assert!(shard.begin_snapshot(b"agent-recover", at));
            assert_eq!(shard.complete_snapshot(b"agent-recover"), 0);
        }
    };
    let mut probe = OwnershipShard::new(config(usize::MAX));
    prepare(&mut probe);
    let max_bytes = probe.memory_stats().total_allocated_bytes();

    let mut shard = OwnershipShard::new(config(max_bytes));
    prepare(&mut shard);
    shard.advance_time(500);
    for at in [500, 510] {
        assert!(shard.begin_snapshot(b"agent-recover", at), "{at}");
        assert_eq!(shard.complete_snapshot(b"agent-recover"), 0);
    }
    assert!(shard.memory_stats().total_allocated_bytes() <= max_bytes);
    assert_accounting(&shard);
}

#[test]
fn remote_bearing_renewal_does_not_block_older_owner_enrichment() {
    // Oracle: only an OPEN carries owner metadata (update_lease contract), so
    // a renewal carrying only a remote must not order owner enrichment. Omitted
    // at 70, a renewal at 50 with a remote and an enriched OPEN at 20 both
    // clamp to 70; the OPEN's owner applies in either order.
    let o = owner(b"agent-split", 1, b"", b"");
    let o_enriched = owner(b"agent-split", 1, b"ctr-enriched", b"wl-enriched");
    let sock = EndpointKey::new(1, 6, ip6(191), 443);
    let key = EventKey::Endpoint(sock);
    let remote = RemoteEndpoint {
        ip: ip6(192),
        port: 443,
    };
    let mut renew = socket_ev(LeaseOp::Renew, key, 1, 0, 50, 60, false);
    renew.remote = Some(remote);
    let mut open = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    open.remote = Some(remote);
    for renew_first in [true, false] {
        let mut shard = omitted_shard(
            b"agent-split",
            &o,
            &[socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false)],
        );
        let order = if renew_first {
            [(&o, &renew), (&o_enriched, &open)]
        } else {
            [(&o_enriched, &open), (&o, &renew)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 65, 0) {
            LookupOutcome::Found {
                owner_id,
                remote: found,
                ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-enriched",
                    "renew_first={renew_first}"
                );
                assert_eq!(found, Some(remote), "renew_first={renew_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_accounting(&shard);
    }
}

#[test]
fn renewal_of_a_displaced_reported_lease_ignores_the_snapshot_that_reported_it() {
    // Oracle: a snapshot only omits leases it did not report (design.md
    // snapshot reconciliation). A was reported at 70, so after B displaces it
    // under history_cap = 1 and closes at 80, A's renewal at 90 owns the
    // socket again rather than being closed at 70.
    let a = owner(b"agent-shown", 1, b"", b"");
    let b = owner(b"agent-shown", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(193), 443);
    let key = EventKey::Endpoint(k);
    let lookup = LookupKey::Endpoint(k);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    let open_a = socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false);
    assert_eq!(shard.apply_event(&a, &open_a), Ok(true));
    assert!(shard.begin_snapshot(b"agent-shown", 70));
    let report_a = socket_ev(LeaseOp::Snapshot, key, 1, 0, 70, 600, false);
    assert_eq!(shard.apply_event(&a, &report_a), Ok(true));
    assert_eq!(shard.complete_snapshot(b"agent-shown"), 0);
    let open_b = socket_ev(LeaseOp::Open, key, 2, 75, 75, 600, false);
    assert_eq!(shard.apply_event(&b, &open_b), Ok(true));
    assert_eq!(shard.stats().history_evicted, 1);
    assert_eq!(found_pid(&shard, &lookup, 76), Some(2));
    let close_b = socket_ev(LeaseOp::Close, key, 2, 75, 80, 600, true);
    assert_eq!(shard.apply_event(&b, &close_b), Ok(true));
    let renew_a = socket_ev(LeaseOp::Renew, key, 1, 0, 90, 600, false);
    assert_eq!(shard.apply_event(&a, &renew_a), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 95), Some(1));
    assert!(shard.is_address_monitored(1, ip6(193)));
    assert_accounting(&shard);
}

#[test]
fn renewal_ending_exactly_at_a_later_omitting_snapshot_is_closed() {
    // Oracle: the reverse delivery order
    // (fresh_renewal_ending_exactly_at_its_omitting_snapshot_is_closed): a
    // renewal at 10 (TTL 60) ending exactly at the omitting snapshot (70) is
    // closed there with no presence, whichever arrives first.
    let o = owner(b"agent-eq-first", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(194), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(195)));
    let mut shard = pruned_replay_shard(b"agent-eq-first", &[]);
    for ev in [
        socket_ev(LeaseOp::Renew, sock_ev, 1, 0, 10, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 10, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    assert!(shard.begin_snapshot(b"agent-eq-first", 70));
    assert_eq!(shard.complete_snapshot(b"agent-eq-first"), 2);
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(sock), 65, 0),
        LookupOutcome::Found { closed: true, .. }
    ));
    assert!(!shard.is_address_monitored(1, ip6(194)));
    assert!(!shard.is_address_monitored(1, ip6(195)));
    assert_accounting(&shard);
}

#[test]
fn shorter_enriched_open_supplies_owner_after_a_clamped_remote_renewal() {
    // Oracle: owner metadata comes only from an OPEN and is ordered by its own
    // observation time (update_lease contract), not by projected validity.
    // Omitted at 70, a remote-bearing renewal at 50 and an enriched OPEN at 5
    // ending at 65 yield the OPEN's owner and the renewal's newer remote in
    // either order.
    let o = owner(b"agent-short", 1, b"", b"");
    let o_enriched = owner(b"agent-short", 1, b"ctr-short", b"wl-short");
    let sock = EndpointKey::new(1, 6, ip6(196), 443);
    let key = EventKey::Endpoint(sock);
    let newer = RemoteEndpoint {
        ip: ip6(197),
        port: 443,
    };
    let older = RemoteEndpoint {
        ip: ip6(198),
        port: 443,
    };
    let mut renew = socket_ev(LeaseOp::Renew, key, 1, 0, 50, 60, false);
    renew.remote = Some(newer);
    let mut open = socket_ev(LeaseOp::Open, key, 1, 0, 5, 60, false);
    open.remote = Some(older);
    for renew_first in [true, false] {
        let mut shard = omitted_shard(
            b"agent-short",
            &o,
            &[socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false)],
        );
        let order = if renew_first {
            [(&o, &renew), (&o_enriched, &open)]
        } else {
            [(&o_enriched, &open), (&o, &renew)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 60, 0) {
            LookupOutcome::Found {
                owner_id, remote, ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-short",
                    "renew_first={renew_first}"
                );
                assert_eq!(remote, Some(newer), "renew_first={renew_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_accounting(&shard);
    }
}

#[test]
fn close_of_a_displaced_reported_lease_keeps_its_history() {
    // Oracle: a snapshot only omits leases it did not report (design.md
    // snapshot reconciliation). A was reported at 70; after B displaces it
    // under history_cap = 1 and closes at 80, A's CLOSE at 100 keeps A valid
    // through 100 instead of clamping it to the snapshot that reported it.
    let a = owner(b"agent-shown-close", 1, b"", b"");
    let b = owner(b"agent-shown-close", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(199), 443);
    let key = EventKey::Endpoint(k);
    let lookup = LookupKey::Endpoint(k);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    let open_a = socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false);
    assert_eq!(shard.apply_event(&a, &open_a), Ok(true));
    assert!(shard.begin_snapshot(b"agent-shown-close", 70));
    let report_a = socket_ev(LeaseOp::Snapshot, key, 1, 0, 70, 600, false);
    assert_eq!(shard.apply_event(&a, &report_a), Ok(true));
    assert_eq!(shard.complete_snapshot(b"agent-shown-close"), 0);
    let open_b = socket_ev(LeaseOp::Open, key, 2, 75, 75, 600, false);
    assert_eq!(shard.apply_event(&b, &open_b), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 76), Some(2));
    let close_b = socket_ev(LeaseOp::Close, key, 2, 75, 80, 600, true);
    assert_eq!(shard.apply_event(&b, &close_b), Ok(true));
    let close_a = socket_ev(LeaseOp::Close, key, 1, 0, 100, 600, true);
    assert_eq!(shard.apply_event(&a, &close_a), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 90), Some(1));
    assert_eq!(found_pid(&shard, &lookup, 100), None);
    assert_accounting(&shard);
}

#[test]
fn omission_cap_on_an_enriched_lease_keeps_its_newer_metadata() {
    // Oracle: a redelivered OPEN observed before the enrichment (update_lease
    // ordering contract) never replaces the newer owner and remote, whether
    // or not an omission snapshot capped the lease in between.
    let plain = owner(b"agent-rollback", 1, b"", b"");
    let enriched = owner(b"agent-rollback", 1, b"ctr-rollback", b"wl-rollback");
    let k = EndpointKey::new(1, 6, ip6(200), 443);
    let key = EventKey::Endpoint(k);
    let r_old = RemoteEndpoint {
        ip: ip6(201),
        port: 443,
    };
    let r_new = RemoteEndpoint {
        ip: ip6(202),
        port: 443,
    };
    let mut open = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    open.remote = Some(r_old);
    let mut enrich = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    enrich.remote = Some(r_new);
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    assert_eq!(shard.apply_event(&plain, &open), Ok(true));
    assert_eq!(shard.apply_event(&enriched, &enrich), Ok(true));
    shard.advance_time(81);
    assert!(shard.begin_snapshot(b"agent-rollback", 90));
    assert_eq!(shard.complete_snapshot(b"agent-rollback"), 0);
    assert_eq!(shard.apply_event(&plain, &open), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(k), 50, 0) {
        LookupOutcome::Found {
            owner_id, remote, ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-rollback");
            assert_eq!(remote, Some(r_new));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn snapshot_at_the_finish_of_an_expired_lease_closes_it() {
    // Oracle: the same snapshot completed before the clock advances
    // (renewal_ending_exactly_at_a_later_omitting_snapshot_is_closed): a
    // lease ending exactly at an omitting snapshot is closed there. An already
    // expired lease adds no omission count.
    let o = owner(b"agent-eq-late", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(203), 443);
    let sock_ev = EventKey::Endpoint(sock);
    let addr_ev = EventKey::Address(AddrKey::new(1, ip6(204)));
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    for ev in [
        socket_ev(LeaseOp::Open, sock_ev, 1, 0, 0, 60, false),
        socket_ev(LeaseOp::AddrOpen, addr_ev, 2, 0, 0, 60, false),
    ] {
        assert_eq!(shard.apply_event(&o, &ev), Ok(true));
    }
    shard.advance_time(61);
    assert!(shard.begin_snapshot(b"agent-eq-late", 60));
    assert_eq!(shard.complete_snapshot(b"agent-eq-late"), 0);
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(sock), 30, 0),
        LookupOutcome::Found { closed: true, .. }
    ));
    assert!(!shard.is_address_monitored(1, ip6(203)));
    assert!(!shard.is_address_monitored(1, ip6(204)));
    assert_accounting(&shard);
}

#[test]
fn lower_ranked_close_never_erases_a_displaced_lease_snapshot_membership() {
    // Oracle: a snapshot only omits leases it did not report (design.md
    // snapshot reconciliation), and an unrelated close cannot change what a
    // snapshot reported. A was reported at 70 and displaced by B; a
    // lower-ranked closed C ending at 60 and B's close at 80 still leave A's
    // CLOSE at 100 valid through 100.
    let a = owner(b"agent-members", 1, b"", b"");
    let b = owner(b"agent-members", 2, b"", b"");
    let c = owner(b"agent-members", 3, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(205), 443);
    let key = EventKey::Endpoint(k);
    let lookup = LookupKey::Endpoint(k);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    let open_a = socket_ev(LeaseOp::Open, key, 1, 0, 0, 600, false);
    assert_eq!(shard.apply_event(&a, &open_a), Ok(true));
    assert!(shard.begin_snapshot(b"agent-members", 70));
    let report_a = socket_ev(LeaseOp::Snapshot, key, 1, 0, 70, 600, false);
    assert_eq!(shard.apply_event(&a, &report_a), Ok(true));
    assert_eq!(shard.complete_snapshot(b"agent-members"), 0);
    let open_b = socket_ev(LeaseOp::Open, key, 2, 75, 75, 600, false);
    assert_eq!(shard.apply_event(&b, &open_b), Ok(true));
    let close_c = socket_ev(LeaseOp::Close, key, 3, 50, 60, 600, true);
    assert_eq!(shard.apply_event(&c, &close_c), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 76), Some(2));
    let close_b = socket_ev(LeaseOp::Close, key, 2, 75, 80, 600, true);
    assert_eq!(shard.apply_event(&b, &close_b), Ok(true));
    let close_a = socket_ev(LeaseOp::Close, key, 1, 0, 100, 600, true);
    assert_eq!(shard.apply_event(&a, &close_a), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 90), Some(1));
    assert_accounting(&shard);
}

#[test]
fn capped_enrichment_order_ignores_projected_validity() {
    // Oracle: owner metadata is ordered by how much it carries and then by
    // observation time (update_lease contract), never by lease deadline. Open
    // at 0 with a container and remote R1, omitted at 70; a plain renewal at
    // 50 and an OPEN at 5 adding a workload identity and remote R2 leave the
    // workload identity and R2 in either order.
    let o = owner(b"agent-order", 1, b"ctr-order", b"");
    let o_wl = owner(b"agent-order", 1, b"ctr-order", b"wl-order");
    let k = EndpointKey::new(1, 6, ip6(206), 443);
    let key = EventKey::Endpoint(k);
    let r1 = RemoteEndpoint {
        ip: ip6(207),
        port: 443,
    };
    let r2 = RemoteEndpoint {
        ip: ip6(208),
        port: 443,
    };
    let mut open = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    open.remote = Some(r1);
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 50, 60, false);
    let mut enrich = socket_ev(LeaseOp::Open, key, 1, 0, 5, 60, false);
    enrich.remote = Some(r2);
    for renew_first in [true, false] {
        let mut shard = omitted_shard(b"agent-order", &o, &[open]);
        let order = if renew_first {
            [(&o, &renew), (&o_wl, &enrich)]
        } else {
            [(&o_wl, &enrich), (&o, &renew)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        match shard.lookup_with_skew(&LookupKey::Endpoint(k), 30, 0) {
            LookupOutcome::Found {
                owner_id, remote, ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().workload_identity,
                    b"wl-order",
                    "renew_first={renew_first}"
                );
                assert_eq!(remote, Some(r2), "renew_first={renew_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_accounting(&shard);
    }
}

#[test]
fn snapshot_member_refused_by_history_cap_keeps_its_membership() {
    // Oracle: a snapshot only omits leases it did not report (design.md
    // snapshot reconciliation). A is reported at 70 but outranked by B under
    // history_cap = 1; after B closes at 80, A's CLOSE at 100 keeps A valid
    // through 100 instead of clamping it to the snapshot that reported it.
    let a = owner(b"agent-refused", 1, b"", b"");
    let b = owner(b"agent-refused", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(209), 443);
    let key = EventKey::Endpoint(k);
    let lookup = LookupKey::Endpoint(k);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    let open_b = socket_ev(LeaseOp::Open, key, 2, 60, 60, 600, false);
    assert_eq!(shard.apply_event(&b, &open_b), Ok(true));
    assert!(shard.begin_snapshot(b"agent-refused", 70));
    for (o, ev) in [
        (&b, socket_ev(LeaseOp::Snapshot, key, 2, 60, 70, 600, false)),
        (&a, socket_ev(LeaseOp::Snapshot, key, 1, 0, 70, 60, false)),
    ] {
        assert_eq!(shard.apply_event(o, &ev), Ok(true));
    }
    assert_eq!(shard.complete_snapshot(b"agent-refused"), 0);
    assert_eq!(found_pid(&shard, &lookup, 75), Some(2));
    let close_b = socket_ev(LeaseOp::Close, key, 2, 60, 80, 600, true);
    assert_eq!(shard.apply_event(&b, &close_b), Ok(true));
    let close_a = socket_ev(LeaseOp::Close, key, 1, 0, 100, 60, true);
    assert_eq!(shard.apply_event(&a, &close_a), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 90), Some(1));
    assert_accounting(&shard);
}

#[test]
fn lease_displaced_inside_the_snapshot_that_reported_it_keeps_its_membership() {
    // Oracle: a snapshot only omits leases it did not report (design.md
    // snapshot reconciliation), whatever order its members arrive in. A and B
    // are both reported at 70 and B displaces A under history_cap = 1; after B
    // closes at 80, A's CLOSE at 100 keeps A valid through 100.
    let a = owner(b"agent-inside", 1, b"", b"");
    let b = owner(b"agent-inside", 2, b"", b"");
    let k = EndpointKey::new(1, 6, ip6(210), 443);
    let key = EventKey::Endpoint(k);
    let lookup = LookupKey::Endpoint(k);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        ..ShardConfig::default()
    });
    assert!(shard.begin_snapshot(b"agent-inside", 70));
    for (o, ev) in [
        (&a, socket_ev(LeaseOp::Snapshot, key, 1, 0, 70, 60, false)),
        (&b, socket_ev(LeaseOp::Snapshot, key, 2, 60, 70, 600, false)),
    ] {
        assert_eq!(shard.apply_event(o, &ev), Ok(true));
    }
    assert_eq!(shard.complete_snapshot(b"agent-inside"), 0);
    assert_eq!(found_pid(&shard, &lookup, 75), Some(2));
    let close_b = socket_ev(LeaseOp::Close, key, 2, 60, 80, 600, true);
    assert_eq!(shard.apply_event(&b, &close_b), Ok(true));
    let close_a = socket_ev(LeaseOp::Close, key, 1, 0, 100, 60, true);
    assert_eq!(shard.apply_event(&a, &close_a), Ok(true));
    assert_eq!(found_pid(&shard, &lookup, 90), Some(1));
    assert_accounting(&shard);
}

#[test]
fn refused_membership_of_an_outranked_member_leaves_the_snapshot_incomplete() {
    // Oracle: the byte ceiling set to exactly what B, C and B's report use, so
    // recording outranked A's membership must be refused, and design.md: a
    // snapshot missing a member's evidence never closes anything as omitted.
    // C, unreported, therefore stays open.
    let a = owner(b"agent-full-member", 1, b"", b"");
    let b = owner(b"agent-full-member", 2, b"", b"");
    let k = EventKey::Endpoint(EndpointKey::new(1, 6, ip6(211), 443));
    let other = EndpointKey::new(1, 6, ip6(212), 443);
    let other_ev = EventKey::Endpoint(other);
    let config = |max_bytes| ShardConfig {
        history_cap: 1,
        ..budget_config(max_bytes)
    };
    let prepare = |shard: &mut OwnershipShard| {
        for ev in [
            socket_ev(LeaseOp::Open, k, 2, 60, 60, 600, false),
            socket_ev(LeaseOp::Open, other_ev, 3, 0, 0, 600, false),
        ] {
            assert_eq!(shard.apply_event(&b, &ev), Ok(true));
        }
        assert!(shard.begin_snapshot(b"agent-full-member", 70));
        let report_b = socket_ev(LeaseOp::Snapshot, k, 2, 60, 70, 600, false);
        assert_eq!(shard.apply_event(&b, &report_b), Ok(true));
    };
    let mut probe = OwnershipShard::new(config(usize::MAX));
    prepare(&mut probe);
    let mut shard = OwnershipShard::new(config(probe.memory_stats().total_allocated_bytes()));
    prepare(&mut shard);

    let report_a = socket_ev(LeaseOp::Snapshot, k, 1, 0, 70, 60, false);
    assert_eq!(shard.apply_event(&a, &report_a), Ok(false));
    assert_eq!(shard.complete_snapshot(b"agent-full-member"), 0);
    assert_eq!(shard.stats().incomplete_snapshots, 1);
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(other), 80, 0),
        LookupOutcome::Found { closed: false, .. }
    ));
    assert_accounting(&shard);
}

#[test]
fn cache_resolved_workload_counts_like_an_explicit_one() {
    // Oracle: the workload-cache contract makes a cached workload identity
    // part of the owner exactly as if the event carried it, so under an
    // omission cap an OPEN observed at 10 that is no richer cannot replace the
    // owner the cache-resolved OPEN supplied at 30.
    let cached = owner(b"agent-rich", 1, b"ctr-rich", b"");
    let other = owner(b"agent-rich", 1, b"ctr-other", b"wl-other");
    let k = EndpointKey::new(1, 6, ip6(216), 443);
    let key = EventKey::Endpoint(k);
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    assert!(shard.put_workload_identity(1, b"agent-rich", b"ctr-rich", b"wl-rich"));
    shard.advance_time(0);
    let first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    assert_eq!(shard.apply_event(&cached, &first), Ok(true));
    shard.advance_time(81);
    assert!(shard.begin_snapshot(b"agent-rich", 90));
    assert_eq!(shard.complete_snapshot(b"agent-rich"), 0);
    let reopen = socket_ev(LeaseOp::Open, key, 1, 0, 30, 60, false);
    assert_eq!(shard.apply_event(&cached, &reopen), Ok(true));
    let late = socket_ev(LeaseOp::Open, key, 1, 0, 10, 60, false);
    assert_eq!(shard.apply_event(&other, &late), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(k), 30, 0) {
        LookupOutcome::Found { owner_id, .. } => {
            let found = shard.owner(owner_id).unwrap();
            assert_eq!(found.container_id, b"ctr-rich");
            assert_eq!(found.workload_identity, b"wl-rich");
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn shorter_capped_open_never_replaces_metadata_seen_later() {
    // Oracle: design.md requires arrival-order independence and keeps the
    // metadata of the latest observation. OPEN [0, 80) observed at 20 with
    // remote R2 expires and is omitted at 90; an OPEN observed at 10 (validity
    // to 70) is older, so the owner and remote from 20 remain.
    let newer = owner(b"agent-order", 1, b"ctr-newer", b"");
    let older = owner(b"agent-order", 1, b"ctr-older", b"");
    let sock = EndpointKey::new(1, 6, ip6(217), 443);
    let key = EventKey::Endpoint(sock);
    let r2 = RemoteEndpoint {
        ip: ip6(218),
        port: 443,
    };
    let r1 = RemoteEndpoint {
        ip: ip6(219),
        port: 443,
    };
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let mut first = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    first.remote = Some(r2);
    assert_eq!(shard.apply_event(&newer, &first), Ok(true));
    shard.advance_time(81);
    assert!(shard.begin_snapshot(b"agent-order", 90));
    assert_eq!(shard.complete_snapshot(b"agent-order"), 0);
    let mut late = socket_ev(LeaseOp::Open, key, 1, 0, 10, 60, false);
    late.remote = Some(r1);
    assert_eq!(shard.apply_event(&older, &late), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 30, 0) {
        LookupOutcome::Found {
            owner_id, remote, ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-newer");
            assert_eq!(remote, Some(r2));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn refused_member_renewed_before_completion_stays_live() {
    // Oracle: the snapshot contract closes only leases the snapshot omitted.
    // A reported at 70 was refused by the history cap, then renewed at 90
    // after B closed; completing the snapshot must not close A.
    let a = owner(b"agent-renewed", 1, b"", b"");
    let b = owner(b"agent-renewed", 2, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(220), 443);
    let key = EventKey::Endpoint(sock);
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    assert!(shard.begin_snapshot(b"agent-renewed", 70));
    let report_b = socket_ev(LeaseOp::Snapshot, key, 2, 60, 70, 600, false);
    assert_eq!(shard.apply_event(&b, &report_b), Ok(true));
    let report_a = socket_ev(LeaseOp::Snapshot, key, 1, 0, 70, 60, false);
    assert_eq!(shard.apply_event(&a, &report_a), Ok(true));
    let close_b = socket_ev(LeaseOp::Close, key, 2, 60, 80, 600, true);
    assert_eq!(shard.apply_event(&b, &close_b), Ok(true));
    let renew_a = socket_ev(LeaseOp::Renew, key, 1, 0, 90, 60, false);
    assert_eq!(shard.apply_event(&a, &renew_a), Ok(true));
    shard.complete_snapshot(b"agent-renewed");
    assert!(matches!(
        shard.lookup_with_skew(&LookupKey::Endpoint(sock), 100, 0),
        LookupOutcome::Found { closed: false, .. }
    ));
    assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 100), Some(1));
    assert_accounting(&shard);
}

#[test]
fn close_after_ttl_lapse_matches_close_before_open() {
    // Oracle: design.md requires arrival-order independence, and a CLOSE at
    // 65 ends validity at 65. OPEN [0, 60) with CLOSE(65) is owned at 63 in
    // either delivery order.
    let o = owner(b"agent-lapse", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(221), 443);
    let key = EventKey::Endpoint(sock);
    let open = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    let close = socket_ev(LeaseOp::Close, key, 1, 0, 65, 60, true);
    for close_first in [true, false] {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        let order = if close_first {
            [&close, &open]
        } else {
            [&open, &close]
        };
        for ev in order {
            assert_eq!(shard.apply_event(&o, ev), Ok(true));
        }
        assert_eq!(
            found_pid(&shard, &LookupKey::Endpoint(sock), 63),
            Some(1),
            "close_first={close_first}"
        );
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), None);
        assert_accounting(&shard);
    }
}

#[test]
fn close_after_capped_redelivery_still_reconciles_with_the_omission() {
    // Oracle: design.md requires arrival-order independence, and a CLOSE at
    // 65 ends validity at 65. OPEN [0, 60) omitted at 70, then CLOSE(65), is
    // owned at 63 whether or not the original OPEN is redelivered first.
    let o = owner(b"agent-redeliver", 1, b"", b"");
    let sock = EndpointKey::new(1, 6, ip6(222), 443);
    let key = EventKey::Endpoint(sock);
    let open = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    let close = socket_ev(LeaseOp::Close, key, 1, 0, 65, 60, true);
    for redeliver in [false, true] {
        let mut shard = omitted_shard(b"agent-redeliver", &o, &[open]);
        if redeliver {
            assert_eq!(shard.apply_event(&o, &open), Ok(true));
        }
        assert_eq!(shard.apply_event(&o, &close), Ok(true));
        assert_eq!(
            found_pid(&shard, &LookupKey::Endpoint(sock), 63),
            Some(1),
            "redeliver={redeliver}"
        );
        assert_eq!(found_pid(&shard, &LookupKey::Endpoint(sock), 65), None);
        assert_accounting(&shard);
    }
}

#[test]
fn reaffirmed_metadata_outranks_an_older_delayed_open() {
    // Oracle: design.md keeps the metadata of the latest observation. B/R2
    // replaced A at 10 and was reaffirmed at 30; after omission at 100 a
    // delayed OPEN observed at 20 with C/R3 is older and must not apply.
    let a = owner(b"agent-reaffirm", 1, b"ctr-a", b"");
    let b = owner(b"agent-reaffirm", 1, b"ctr-b", b"");
    let c = owner(b"agent-reaffirm", 1, b"ctr-c", b"");
    let sock = EndpointKey::new(1, 6, ip6(223), 443);
    let key = EventKey::Endpoint(sock);
    let r2 = RemoteEndpoint {
        ip: ip6(224),
        port: 443,
    };
    let r3 = RemoteEndpoint {
        ip: ip6(225),
        port: 443,
    };
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    assert_eq!(shard.apply_event(&a, &first), Ok(true));
    let mut update = socket_ev(LeaseOp::Open, key, 1, 0, 10, 60, false);
    update.remote = Some(r2);
    assert_eq!(shard.apply_event(&b, &update), Ok(true));
    let mut reaffirm = socket_ev(LeaseOp::Open, key, 1, 0, 30, 60, false);
    reaffirm.remote = Some(r2);
    assert_eq!(shard.apply_event(&b, &reaffirm), Ok(true));
    shard.advance_time(91);
    assert!(shard.begin_snapshot(b"agent-reaffirm", 100));
    assert_eq!(shard.complete_snapshot(b"agent-reaffirm"), 0);
    let mut late = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    late.remote = Some(r3);
    assert_eq!(shard.apply_event(&c, &late), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 40, 0) {
        LookupOutcome::Found {
            owner_id, remote, ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-b");
            assert_eq!(remote, Some(r2));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn plain_renewal_does_not_hide_a_later_metadata_reaffirmation() {
    // Oracle: design.md keeps the metadata of the latest observation. B/R2
    // replaced A at 10, a metadata-free renewal at 40 extended validity, and
    // B/R2 was reaffirmed at 30; after omission at 110 a delayed OPEN observed
    // at 20 with C/R3 is older than the reaffirmation and must not apply.
    let a = owner(b"agent-plain", 1, b"ctr-a", b"");
    let b = owner(b"agent-plain", 1, b"ctr-b", b"");
    let c = owner(b"agent-plain", 1, b"ctr-c", b"");
    let sock = EndpointKey::new(1, 6, ip6(226), 443);
    let key = EventKey::Endpoint(sock);
    let r2 = RemoteEndpoint {
        ip: ip6(227),
        port: 443,
    };
    let r3 = RemoteEndpoint {
        ip: ip6(228),
        port: 443,
    };
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    assert_eq!(shard.apply_event(&a, &first), Ok(true));
    let mut enrich = socket_ev(LeaseOp::Open, key, 1, 0, 10, 60, false);
    enrich.remote = Some(r2);
    assert_eq!(shard.apply_event(&b, &enrich), Ok(true));
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 40, 60, false);
    assert_eq!(shard.apply_event(&b, &renew), Ok(true));
    let mut reaffirm = socket_ev(LeaseOp::Open, key, 1, 0, 30, 60, false);
    reaffirm.remote = Some(r2);
    assert_eq!(shard.apply_event(&b, &reaffirm), Ok(true));
    shard.advance_time(101);
    assert!(shard.begin_snapshot(b"agent-plain", 110));
    assert_eq!(shard.complete_snapshot(b"agent-plain"), 0);
    let mut late = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    late.remote = Some(r3);
    assert_eq!(shard.apply_event(&c, &late), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 50, 0) {
        LookupOutcome::Found {
            owner_id, remote, ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-b");
            assert_eq!(remote, Some(r2));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn refused_membership_is_scoped_to_its_own_key() {
    // Oracle: the snapshot contract closes every lease the snapshot omits. A
    // refused report of lease 1 on one endpoint says nothing about lease 1 on
    // another endpoint, which the snapshot at 70 omitted and so ends at 70.
    let a = owner(b"agent-scoped", 1, b"", b"");
    let b = owner(b"agent-scoped", 2, b"", b"");
    let reported = EndpointKey::new(1, 6, ip6(229), 443);
    let omitted = EndpointKey::new(1, 6, ip6(230), 443);
    let (reported_ev, omitted_ev) = (EventKey::Endpoint(reported), EventKey::Endpoint(omitted));
    let mut shard = OwnershipShard::new(ShardConfig {
        history_cap: 1,
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let open = socket_ev(LeaseOp::Open, omitted_ev, 1, 0, 0, 600, false);
    assert_eq!(shard.apply_event(&a, &open), Ok(true));
    assert!(shard.begin_snapshot(b"agent-scoped", 70));
    let report_b = socket_ev(LeaseOp::Snapshot, reported_ev, 2, 60, 70, 600, false);
    assert_eq!(shard.apply_event(&b, &report_b), Ok(true));
    let report_a = socket_ev(LeaseOp::Snapshot, reported_ev, 1, 0, 70, 60, false);
    assert_eq!(shard.apply_event(&a, &report_a), Ok(true));
    shard.complete_snapshot(b"agent-scoped");
    let omitted_lookup = LookupKey::Endpoint(omitted);
    assert_eq!(found_pid(&shard, &omitted_lookup, 60), Some(1));
    assert_eq!(found_pid(&shard, &omitted_lookup, 80), None);
    assert_accounting(&shard);
}

#[test]
fn delayed_first_enrichment_applies_after_a_plain_renewal() {
    // Oracle: design.md requires arrival-order independence. A metadata-free
    // renewal at 40 carries no owner or remote, so the enriched OPEN observed
    // at 30 supplies both in either order, including after omission at 110.
    let plain = owner(b"agent-first", 1, b"", b"");
    let rich = owner(b"agent-first", 1, b"ctr-first", b"");
    let sock = EndpointKey::new(1, 6, ip6(231), 443);
    let key = EventKey::Endpoint(sock);
    let remote = RemoteEndpoint {
        ip: ip6(232),
        port: 443,
    };
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    assert_eq!(shard.apply_event(&plain, &first), Ok(true));
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 40, 60, false);
    assert_eq!(shard.apply_event(&plain, &renew), Ok(true));
    let mut enriched = socket_ev(LeaseOp::Open, key, 1, 0, 30, 60, false);
    enriched.remote = Some(remote);
    assert_eq!(shard.apply_event(&rich, &enriched), Ok(true));
    shard.advance_time(101);
    assert!(shard.begin_snapshot(b"agent-first", 110));
    assert_eq!(shard.complete_snapshot(b"agent-first"), 0);
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 50, 0) {
        LookupOutcome::Found {
            owner_id,
            remote: found,
            ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-first");
            assert_eq!(found, Some(remote));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn delayed_replacement_metadata_applies_after_a_plain_renewal() {
    // Oracle: design.md requires arrival-order independence and keeps the
    // metadata of the latest observation. A/R1 was observed at 0; a
    // metadata-free renewal at 40 observes neither, so B/R2 observed at 30
    // replaces both in either order, including after omission at 110.
    let a = owner(b"agent-replace", 1, b"ctr-a", b"");
    let b = owner(b"agent-replace", 1, b"ctr-b", b"");
    let sock = EndpointKey::new(1, 6, ip6(233), 443);
    let key = EventKey::Endpoint(sock);
    let r1 = RemoteEndpoint {
        ip: ip6(234),
        port: 443,
    };
    let r2 = RemoteEndpoint {
        ip: ip6(235),
        port: 443,
    };
    let mut first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    first.remote = Some(r1);
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 40, 60, false);
    let mut replace = socket_ev(LeaseOp::Open, key, 1, 0, 30, 60, false);
    replace.remote = Some(r2);
    for renew_first in [true, false] {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        assert_eq!(shard.apply_event(&a, &first), Ok(true));
        let order = if renew_first {
            [(&a, &renew), (&b, &replace)]
        } else {
            [(&b, &replace), (&a, &renew)]
        };
        for (owner_in, ev) in order {
            assert_eq!(shard.apply_event(owner_in, ev), Ok(true));
        }
        shard.advance_time(101);
        assert!(shard.begin_snapshot(b"agent-replace", 110));
        assert_eq!(shard.complete_snapshot(b"agent-replace"), 0);
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 50, 0) {
            LookupOutcome::Found {
                owner_id, remote, ..
            } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-b",
                    "renew_first={renew_first}"
                );
                assert_eq!(remote, Some(r2), "renew_first={renew_first}");
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_accounting(&shard);
    }
}

#[test]
fn older_metadata_after_a_plain_renewal_never_replaces_a_later_one() {
    // Oracle: design.md keeps the metadata of the latest observation. After a
    // metadata-free renewal at 40, B/R2 observed at 30 applies, and C/R3
    // observed at 20 is older than B/R2 and must not replace it.
    let a = owner(b"agent-older", 1, b"ctr-a", b"");
    let b = owner(b"agent-older", 1, b"ctr-b", b"");
    let c = owner(b"agent-older", 1, b"ctr-c", b"");
    let sock = EndpointKey::new(1, 6, ip6(236), 443);
    let key = EventKey::Endpoint(sock);
    let remote = |last| RemoteEndpoint {
        ip: ip6(last),
        port: 443,
    };
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let mut first = socket_ev(LeaseOp::Open, key, 1, 0, 0, 60, false);
    first.remote = Some(remote(237));
    assert_eq!(shard.apply_event(&a, &first), Ok(true));
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 40, 60, false);
    assert_eq!(shard.apply_event(&a, &renew), Ok(true));
    let mut newer = socket_ev(LeaseOp::Open, key, 1, 0, 30, 60, false);
    newer.remote = Some(remote(238));
    assert_eq!(shard.apply_event(&b, &newer), Ok(true));
    let mut older = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    older.remote = Some(remote(239));
    assert_eq!(shard.apply_event(&c, &older), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 50, 0) {
        LookupOutcome::Found {
            owner_id,
            remote: found,
            ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-b");
            assert_eq!(found, Some(remote(238)));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn plain_renewal_keeps_a_later_initial_observation_ordered() {
    // Oracle: design.md keeps the metadata of the latest observation. B/R2
    // was observed at 20 by the first OPEN; a metadata-free renewal at 40
    // observes neither, so A/R1 observed at 10 is older and must not apply.
    let newer = owner(b"agent-initial", 1, b"ctr-newer", b"");
    let older = owner(b"agent-initial", 1, b"ctr-older", b"");
    let sock = EndpointKey::new(1, 6, ip6(240), 443);
    let key = EventKey::Endpoint(sock);
    let r2 = RemoteEndpoint {
        ip: ip6(241),
        port: 443,
    };
    let r1 = RemoteEndpoint {
        ip: ip6(242),
        port: 443,
    };
    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: 100,
        ..ShardConfig::default()
    });
    shard.advance_time(0);
    let mut first = socket_ev(LeaseOp::Open, key, 1, 0, 20, 60, false);
    first.remote = Some(r2);
    assert_eq!(shard.apply_event(&newer, &first), Ok(true));
    let renew = socket_ev(LeaseOp::Renew, key, 1, 0, 40, 60, false);
    assert_eq!(shard.apply_event(&newer, &renew), Ok(true));
    let mut late = socket_ev(LeaseOp::Open, key, 1, 0, 10, 60, false);
    late.remote = Some(r1);
    assert_eq!(shard.apply_event(&older, &late), Ok(true));
    match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 30, 0) {
        LookupOutcome::Found {
            owner_id, remote, ..
        } => {
            assert_eq!(shard.owner(owner_id).unwrap().container_id, b"ctr-newer");
            assert_eq!(remote, Some(r2));
        }
        other => panic!("expected owner, got {other:?}"),
    }
    assert_accounting(&shard);
}

#[test]
fn older_open_never_replaces_owner_inserted_by_a_later_observation() {
    // Oracle: design.md keeps the metadata of the latest observation. B was
    // observed at 40 by the SNAPSHOT or RENEW that created the lease, so A
    // observed at 10 is older and must not replace it.
    let a = owner(b"agent-inserted", 1, b"ctr-a", b"");
    let b = owner(b"agent-inserted", 1, b"ctr-b", b"");
    let sock = EndpointKey::new(1, 6, ip6(243), 443);
    let key = EventKey::Endpoint(sock);
    for op in [LeaseOp::Snapshot, LeaseOp::Renew] {
        let mut shard = OwnershipShard::new(ShardConfig {
            horizon_secs: 100,
            ..ShardConfig::default()
        });
        shard.advance_time(0);
        let later = socket_ev(op, key, 1, 0, 40, 60, false);
        assert_eq!(shard.apply_event(&b, &later), Ok(true));
        let older = socket_ev(LeaseOp::Open, key, 1, 0, 10, 60, false);
        assert_eq!(shard.apply_event(&a, &older), Ok(true));
        match shard.lookup_with_skew(&LookupKey::Endpoint(sock), 30, 0) {
            LookupOutcome::Found { owner_id, .. } => {
                assert_eq!(
                    shard.owner(owner_id).unwrap().container_id,
                    b"ctr-b",
                    "op={op:?}"
                );
            }
            other => panic!("expected owner, got {other:?}"),
        }
        assert_accounting(&shard);
    }
}
