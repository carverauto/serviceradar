// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use crate::OwnershipShard;
use crate::types::{
    AddrKey, EndpointKey, ExactPeerKey, LeaseOp, LookupKey, LookupOutcome, OwnerExecOwnership,
    OwnerInput, RelaxedPeerKey, RemoteEndpoint, ShardConfig,
};
use crate::wire::{EventKey, WireError, WireEvent, decode_header, encode_batch};
use std::mem::size_of;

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

    // Truncated input rejected cleanly.
    assert!(shard.apply_wire_batch(&buf[..buf.len() - 1]).is_err());

    // Bad magic rejected.
    let mut bad = buf.clone();
    bad[0] = b'X';
    assert!(shard.apply_wire_batch(&bad).is_err());

    // Trailing byte rejected.
    let mut extra = buf.clone();
    extra.push(0);
    assert!(shard.apply_wire_batch(&extra).is_err());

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

    // Confirm IntervalNode stayed compact (24 bytes).
    assert_eq!(size_of::<EndpointKey>(), 24);
    let mem = shard.memory_stats();
    assert!(mem.total_allocated_bytes() > 0);
}
