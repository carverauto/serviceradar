// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Synthetic Phase 0.2/0.3 benchmark and JetStream replay correctness suite
//! mirroring `elixir/serviceradar_core/bench/ownership_replay_spike_test.exs`.
//!
//! Uses only invented documentation-range addresses (`2001:db8::/32`).

mod nats_client;

use nats_client::{DisposableBroker, NatsConn, json_u64};
use serviceradar_ownership_index::wire::{EventKey, WireEvent, encode_batch};
use serviceradar_ownership_index::{
    EndpointKey, ExactPeerKey, LeaseOp, LookupKey, LookupOutcome, OwnerExecOwnership, OwnerInput,
    OwnershipShard, RelaxedPeerKey, RemoteEndpoint, ShardConfig,
};
use std::collections::HashMap;
use std::env;
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const STREAM: &str = "synthetic_ownership";
const SUBJECT: &str = "synthetic.ownership.0";
const CONSUMER: &str = "synthetic_rebuild";
const ROWS_PER_MESSAGE: usize = 500;
const PULL_MESSAGES: usize = 8;
const HORIZON: i64 = 900;
const TTL: u32 = 3600;
const CMDLINE_PAD_LEN: usize = 238;
/// Distinct upstream services that connected endpoints talk to.
const REMOTE_SERVICES: u64 = 4096;

#[derive(Clone, Copy)]
enum Profile {
    Single,
    Mixed,
    Reuse,
}

impl Profile {
    fn parse(raw: &str) -> Self {
        match raw {
            "single" => Self::Single,
            "mixed" => Self::Mixed,
            "reuse" => Self::Reuse,
            other => panic!("unsupported OWNERSHIP_REPLAY_PROFILE={other}"),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Single => "single",
            Self::Mixed => "mixed",
            Self::Reuse => "reuse",
        }
    }

    fn depth(self, id: u64) -> u64 {
        match self {
            Self::Single => 1,
            Self::Mixed => match id % 100 {
                0..=89 => 1,
                90..=98 => 4,
                _ => 32,
            },
            Self::Reuse => match id % 100 {
                0..=69 => 1,
                70..=94 => 4,
                _ => 32,
            },
        }
    }

    fn events_per_100(self) -> u64 {
        match self {
            Self::Single => 500,
            Self::Mixed => 606,
            Self::Reuse => 930,
        }
    }
}

fn synthetic_key(id: u64) -> EventKey {
    let mut local = [0u8; 16];
    local[0..4].copy_from_slice(&0x2001_0db8u32.to_be_bytes());
    let id_be = (id as u128).to_be_bytes();
    local[4..16].copy_from_slice(&id_be[4..16]);

    let mut remote = [0u8; 16];
    remote[0..4].copy_from_slice(&0x2001_0db8u32.to_be_bytes());
    remote[4..8].copy_from_slice(&1u32.to_be_bytes());
    remote[8..16].copy_from_slice(&id.to_be_bytes());

    let port = (10_000 + (id % 50_000)) as u16;
    match id % 20 {
        0..=15 => EventKey::Endpoint(EndpointKey::new(1, 6, local, port)),
        16..=18 => EventKey::ExactPeer(ExactPeerKey::new(1, 6, local, port, remote, 443)),
        _ => EventKey::RelaxedPeer(RelaxedPeerKey::new(1, 17, local, remote, 443)),
    }
}

fn is_connected(id: u64) -> bool {
    matches!(id % 20, 0..=15)
}

/// Representative remote for a connected endpoint lease: each generation of a
/// reused local port talks to its own upstream service.
fn synthetic_remote(id: u64, generation: u64) -> Option<RemoteEndpoint> {
    if !is_connected(id) {
        return None;
    }
    let mut ip = [0u8; 16];
    ip[0..4].copy_from_slice(&0x2001_0db8u32.to_be_bytes());
    ip[4..8].copy_from_slice(&2u32.to_be_bytes());
    ip[8..16].copy_from_slice(&((id + generation) % REMOTE_SERVICES).to_be_bytes());
    Some(RemoteEndpoint { ip, port: 443 })
}

fn lookup_key_of(key: EventKey) -> LookupKey {
    match key {
        EventKey::Endpoint(k) => LookupKey::Endpoint(k),
        EventKey::ExactPeer(k) => LookupKey::ExactPeer(k),
        EventKey::RelaxedPeer(k) => LookupKey::RelaxedPeer(k),
        EventKey::Address(_) => unreachable!("socket key expected"),
    }
}

fn owner_id_for(id: u64, generation: u64, count: u64) -> u64 {
    let owners = (count + 127) / 128;
    (((id - 1) / 128) + generation) % owners + 1
}

struct BatchBuilder {
    cmdline: Vec<u8>,
    owners: Vec<OwnedBatchOwner>,
    owner_map: HashMap<u64, u16>,
    events: Vec<WireEvent>,
    wire_buf: Vec<u8>,
}

struct OwnedBatchOwner {
    agent_id: Vec<u8>,
    pid: u64,
    container_id: Vec<u8>,
    workload_identity: Vec<u8>,
}

impl BatchBuilder {
    fn new() -> Self {
        let mut cmdline = b"synthetic-service ".to_vec();
        cmdline.resize(cmdline.len() + CMDLINE_PAD_LEN, b'x');
        Self {
            cmdline,
            owners: Vec::with_capacity(64),
            owner_map: HashMap::with_capacity(64),
            events: Vec::with_capacity(ROWS_PER_MESSAGE),
            wire_buf: Vec::with_capacity(64 * 1024),
        }
    }

    fn push_event(
        &mut self,
        conn: &mut NatsConn,
        id: u64,
        generation: u64,
        first: i64,
        seen: i64,
        op: LeaseOp,
        count: u64,
        messages: &mut u64,
        total_events: &mut u64,
        total_bytes: &mut u64,
    ) {
        let oid = owner_id_for(id, generation, count);
        let owner_idx = match self.owner_map.get(&oid) {
            Some(&idx) => idx,
            None => {
                let idx = self.owners.len() as u16;
                self.owners.push(OwnedBatchOwner {
                    agent_id: format!("synthetic-agent-{}", oid / 16).into_bytes(),
                    pid: oid,
                    container_id: format!("synthetic-container-{oid}").into_bytes(),
                    workload_identity: format!("synthetic-workload-{oid}").into_bytes(),
                });
                self.owner_map.insert(oid, idx);
                idx
            }
        };
        let closed = op == LeaseOp::Close;
        self.events.push(WireEvent {
            op,
            closed,
            connected: is_connected(id),
            key: synthetic_key(id),
            owner_idx,
            lease_id: id * 32 + generation,
            first_seen: first,
            last_seen: seen,
            ttl_seconds: TTL,
            remote: synthetic_remote(id, generation),
        });
        if self.events.len() == ROWS_PER_MESSAGE {
            self.flush(conn, messages, total_events, total_bytes);
        }
    }

    fn flush(
        &mut self,
        conn: &mut NatsConn,
        messages: &mut u64,
        total_events: &mut u64,
        total_bytes: &mut u64,
    ) {
        if self.events.is_empty() {
            return;
        }
        let seq = *messages + 1;
        let borrowed: Vec<OwnerInput<'_>> = self
            .owners
            .iter()
            .map(|o| OwnerInput {
                agent_id: &o.agent_id,
                pid: o.pid,
                uid: 1000,
                comm: b"synthetic-service",
                cmdline: &self.cmdline,
                container_id: &o.container_id,
                workload_identity: &o.workload_identity,
                exec_ownership: Some(OwnerExecOwnership {
                    state: 1,
                    package_name: b"synthetic-package",
                    installed_version: b"1.0.0",
                    executable_path: b"/usr/bin/synthetic-service",
                }),
            })
            .collect();
        encode_batch(&mut self.wire_buf, seq, false, &borrowed, &self.events)
            .expect("encode SRO1 batch");
        assert!(
            self.wire_buf.len() < 1_048_576,
            "batch {} exceeds 1 MiB: {}",
            seq,
            self.wire_buf.len()
        );
        let reply = conn.request(SUBJECT, &self.wire_buf);
        let ack = String::from_utf8(reply).expect("utf8 ack");
        assert!(!ack.contains("\"error\""), "publish error: {ack}");
        assert_eq!(json_u64(&ack, "seq"), seq);
        assert!(
            !ack.contains("\"duplicate\":true"),
            "unexpected duplicate ack"
        );
        *messages = seq;
        *total_events += self.events.len() as u64;
        *total_bytes += self.wire_buf.len() as u64;
        self.events.clear();
        self.owners.clear();
        self.owner_map.clear();
    }
}

fn seed(conn: &mut NatsConn, count: u64, profile: Profile) -> (u64, u64, u64) {
    let mut builder = BatchBuilder::new();
    let mut messages = 0u64;
    let mut total_events = 0u64;
    let mut total_bytes = 0u64;

    for seen in [-7200i64, -5400, -3600, -1800] {
        for id in 1..=count {
            builder.push_event(
                conn,
                id,
                0,
                -7200,
                seen,
                if seen == -7200 {
                    LeaseOp::Open
                } else {
                    LeaseOp::Renew
                },
                count,
                &mut messages,
                &mut total_events,
                &mut total_bytes,
            );
        }
    }

    for id in 1..=count {
        let depth = profile.depth(id);
        if depth == 1 {
            builder.push_event(
                conn,
                id,
                0,
                -7200,
                0,
                LeaseOp::Renew,
                count,
                &mut messages,
                &mut total_events,
                &mut total_bytes,
            );
        } else {
            let first_close = -25 * (depth as i64 - 1);
            builder.push_event(
                conn,
                id,
                0,
                -7200,
                first_close,
                LeaseOp::Close,
                count,
                &mut messages,
                &mut total_events,
                &mut total_bytes,
            );
            for generation in 1..depth {
                let first = first_close + (generation as i64 - 1) * 25;
                builder.push_event(
                    conn,
                    id,
                    generation,
                    first,
                    first,
                    LeaseOp::Open,
                    count,
                    &mut messages,
                    &mut total_events,
                    &mut total_bytes,
                );
                if generation != depth - 1 {
                    builder.push_event(
                        conn,
                        id,
                        generation,
                        first,
                        first + 25,
                        LeaseOp::Close,
                        count,
                        &mut messages,
                        &mut total_events,
                        &mut total_bytes,
                    );
                }
            }
        }
    }

    // 6 control events: duplicate close, stale renewal after close, expiry boundaries.
    builder.push_event(
        conn,
        count + 1,
        0,
        -120,
        -120,
        LeaseOp::Open,
        count,
        &mut messages,
        &mut total_events,
        &mut total_bytes,
    );
    builder.push_event(
        conn,
        count + 1,
        0,
        -120,
        -60,
        LeaseOp::Close,
        count,
        &mut messages,
        &mut total_events,
        &mut total_bytes,
    );
    builder.push_event(
        conn,
        count + 1,
        0,
        -120,
        -60,
        LeaseOp::Close,
        count,
        &mut messages,
        &mut total_events,
        &mut total_bytes,
    );
    builder.push_event(
        conn,
        count + 1,
        0,
        -120,
        -90,
        LeaseOp::Renew,
        count,
        &mut messages,
        &mut total_events,
        &mut total_bytes,
    );
    builder.push_event(
        conn,
        count + 2,
        0,
        -4000,
        -3601,
        LeaseOp::Open,
        count,
        &mut messages,
        &mut total_events,
        &mut total_bytes,
    );
    builder.push_event(
        conn,
        count + 3,
        0,
        -5000,
        -4501,
        LeaseOp::Open,
        count,
        &mut messages,
        &mut total_events,
        &mut total_bytes,
    );

    builder.flush(conn, &mut messages, &mut total_events, &mut total_bytes);
    (messages, total_events, total_bytes)
}

fn process_rss_bytes() -> u64 {
    let Ok(statm) = fs::read_to_string("/proc/self/statm") else {
        return 0;
    };
    let pages: u64 = statm
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    pages * 4096
}

/// Removes the broker's temporary directory on every exit, including a panic.
struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn temp_dir(tag: &str) -> TempDir {
    let base = env::var("TEST_TMPDIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| env::temp_dir());
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    TempDir(base.join(format!(
        "ownership_replay_{tag}_{nanos}_{}",
        std::process::id()
    )))
}

#[test]
fn replay_sro1_corpus_from_persisted_jetstream() {
    let count: u64 = env::var("OWNERSHIP_REPLAY_KEYS")
        .unwrap_or_else(|_| "2500".to_string())
        .parse()
        .expect("parse OWNERSHIP_REPLAY_KEYS");
    let profile = Profile::parse(
        &env::var("OWNERSHIP_REPLAY_PROFILE").unwrap_or_else(|_| "mixed".to_string()),
    );
    let executable = env::var("NATS_SERVER_BIN").expect("NATS_SERVER_BIN not set");

    assert!((100..=2_500_000).contains(&count) && count % 100 == 0);
    let dir = temp_dir(profile.as_str());

    let seed_start = Instant::now();
    let broker = DisposableBroker::start(&executable, &dir.0);
    let (messages, events, payload_bytes) = {
        let mut conn = broker.connect();
        let create = format!(
            "{{\"name\":\"{STREAM}\",\"subjects\":[\"{SUBJECT}\"],\"storage\":\"file\",\"retention\":\"limits\",\"discard\":\"new\",\"max_age\":7200000000000,\"max_bytes\":25769803776,\"num_replicas\":1}}"
        );
        let resp = conn.request_json(&format!("$JS.API.STREAM.CREATE.{STREAM}"), &create);
        assert!(
            resp.contains("\"storage\":\"file\""),
            "expected file storage"
        );
        assert!(resp.contains("\"discard\":\"new\""), "expected discard new");
        seed(&mut conn, count, profile)
    };
    broker.shutdown();
    let load_s = seed_start.elapsed().as_secs_f64();

    let expected_events = (count / 100) * profile.events_per_100() + 6;
    assert_eq!(events, expected_events);
    println!(
        "ownership_nif_seed profile={} keys={} events={} messages={} payload_bytes={} load_s={:.2} synthetic=true",
        profile.as_str(),
        count,
        events,
        messages,
        payload_bytes,
        load_s
    );

    let broker = DisposableBroker::start(&executable, &dir.0);
    let mut conn = broker.connect();
    let info = conn.request_json(&format!("$JS.API.STREAM.INFO.{STREAM}"), "{}");
    assert_eq!(json_u64(&info, "messages"), messages);
    assert_eq!(json_u64(&info, "first_seq"), 1);
    assert_eq!(json_u64(&info, "last_seq"), messages);

    let rss_before = process_rss_bytes();
    let replay_start = Instant::now();

    let mut shard = OwnershipShard::new(ShardConfig {
        horizon_secs: HORIZON,
        skew_secs: 0,
        history_cap: 32,
        prune_before: Some(-HORIZON),
        ..ShardConfig::default()
    });

    let sid = conn.subscribe("_INBOX.synthetic_replay");
    let create_consumer = format!(
        "{{\"stream_name\":\"{STREAM}\",\"config\":{{\"durable_name\":\"{CONSUMER}\",\"deliver_policy\":\"all\",\"replay_policy\":\"instant\",\"ack_policy\":\"explicit\",\"ack_wait\":60000000000,\"max_ack_pending\":{PULL_MESSAGES}}}}}"
    );
    conn.request_json(
        &format!("$JS.API.CONSUMER.DURABLE.CREATE.{STREAM}.{CONSUMER}"),
        &create_consumer,
    );

    let mut pull_us = 0u128;
    let mut wait_us = 0u128;
    let mut apply_us = 0u128;
    let mut ack_us = 0u128;
    let mut seen_events = 0u64;
    let mut min_seen = 0i64;
    let mut max_seen = -7200i64;
    let mut msg_buf = Vec::with_capacity(64 * 1024);

    let mut next_seq = 1u64;
    while next_seq <= messages {
        let batch = (messages - next_seq + 1).min(PULL_MESSAGES as u64);
        let t0 = Instant::now();
        let req = format!("{{\"batch\":{batch},\"expires\":10000000000}}");
        conn.publish(
            &format!("$JS.API.CONSUMER.MSG.NEXT.{STREAM}.{CONSUMER}"),
            Some("_INBOX.synthetic_replay"),
            req.as_bytes(),
        );
        conn.flush();
        pull_us += t0.elapsed().as_micros();

        for expected_seq in next_seq..(next_seq + batch) {
            let tw = Instant::now();
            let msg = conn.next_message_into(&mut msg_buf);
            assert!(!msg.is_status, "unexpected status message");
            wait_us += tw.elapsed().as_micros();

            let ta = Instant::now();
            let summary = shard
                .apply_wire_batch(&msg_buf[..msg.payload_len])
                .expect("apply SRO1 batch");
            assert_eq!(summary.batch_seq, expected_seq);
            seen_events += summary.event_count as u64;
            min_seen = min_seen.min(summary.min_seen);
            max_seen = max_seen.max(summary.max_seen);
            apply_us += ta.elapsed().as_micros();

            let tk = Instant::now();
            conn.publish(&msg.reply_to, None, b"+ACK");
            ack_us += tk.elapsed().as_micros();
        }
        conn.flush();
        next_seq += batch;
    }

    assert_eq!((seen_events, min_seen, max_seen), (events, -7200, 0));

    let mut settled = false;
    for _ in 0..200 {
        let cinfo = conn.request_json(&format!("$JS.API.CONSUMER.INFO.{STREAM}.{CONSUMER}"), "{}");
        if json_u64(&cinfo, "num_pending") == 0
            && json_u64(&cinfo, "num_ack_pending") == 0
            && json_u64(
                cinfo.split("\"ack_floor\"").nth(1).unwrap_or(""),
                "stream_seq",
            ) == messages
        {
            settled = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(settled, "consumer never reached persisted end of corpus");
    // Initial wheel drain at t=0 reconciles expired leases: query-ready state.
    shard.advance_time(0);
    let replay_elapsed = replay_start.elapsed();
    let replay_us = replay_elapsed.as_micros();
    let rss_after = process_rss_bytes();

    // Full correctness verification (exact parity with ownership_replay_spike_test.exs).
    assert_eq!(shard.key_count() as u64, count + 2);
    for id in 1..=count {
        let lk = lookup_key_of(synthetic_key(id));
        let depth = profile.depth(id);
        assert_eq!(shard.history_depth(&lk) as u64, depth);
        match shard.lookup_with_skew(&lk, 0, 0) {
            LookupOutcome::Found {
                owner_id, remote, ..
            } => {
                let expected = owner_id_for(id, depth - 1, count);
                assert_eq!(shard.owner(owner_id).unwrap().pid, expected);
                assert_eq!(remote, synthetic_remote(id, depth - 1));
            }
            other => panic!("missing current owner for id={id}: {other:?}"),
        }
        assert_eq!(
            shard.lookup_with_skew(&lk, 3600, 0),
            LookupOutcome::NotFound
        );
        if depth > 1 {
            match shard.lookup_with_skew(&lk, -26, 0) {
                LookupOutcome::Found {
                    owner_id, remote, ..
                } => {
                    let expected_prior = owner_id_for(id, depth - 2, count);
                    assert_eq!(shard.owner(owner_id).unwrap().pid, expected_prior);
                    assert_eq!(remote, synthetic_remote(id, depth - 2));
                }
                other => panic!("missing historical owner for id={id}: {other:?}"),
            }
        }
    }

    let closed_key = lookup_key_of(synthetic_key(count + 1));
    assert_eq!(shard.history_depth(&closed_key), 1);
    assert!(matches!(
        shard.lookup_with_skew(&closed_key, -61, 0),
        LookupOutcome::Found { .. }
    ));
    assert_eq!(
        shard.lookup_with_skew(&closed_key, -60, 0),
        LookupOutcome::NotFound
    );
    assert_eq!(
        shard.lookup_with_skew(&closed_key, 0, 0),
        LookupOutcome::NotFound
    );
    // The stale renewal after close did not reactivate the closed key.
    if let EventKey::Endpoint(k) = synthetic_key(count + 1) {
        assert!(!shard.is_address_monitored(k.partition, k.ip));
    }

    let expired_in = lookup_key_of(synthetic_key(count + 2));
    assert!(matches!(
        shard.lookup_with_skew(&expired_in, -2, 0),
        LookupOutcome::Found { .. }
    ));
    assert_eq!(
        shard.lookup_with_skew(&expired_in, 0, 0),
        LookupOutcome::NotFound
    );

    let expired_out = lookup_key_of(synthetic_key(count + 3));
    assert_eq!(shard.history_depth(&expired_out), 0);

    // The t=0 wheel drain expired `expired_in`; it remains in history and its
    // address is no longer monitored.
    assert_eq!(shard.history_depth(&expired_in), 1);
    if let EventKey::Endpoint(k) = synthetic_key(count + 2) {
        assert!(!shard.is_address_monitored(k.partition, k.ip));
    }

    // Batched lookup rate measurement (100,000 queries in 1,000-key batches).
    let lookup_total = 100_000usize;
    let mut queries = Vec::with_capacity(1_000);
    let mut out = Vec::with_capacity(1_000);
    let lookup_start = Instant::now();
    let mut hits = 0usize;
    for base in (1..=lookup_total).step_by(1_000) {
        queries.clear();
        for n in base..(base + 1_000) {
            let id = ((n as u64) * 104_729) % count + 1;
            queries.push((lookup_key_of(synthetic_key(id)), 0));
        }
        shard.lookup_batch(&queries, 0, &mut out);
        hits += out
            .iter()
            .filter(|r| matches!(r, LookupOutcome::Found { .. }))
            .count();
    }
    let lookup_elapsed = lookup_start.elapsed().as_secs_f64();
    assert_eq!(hits, lookup_total);

    let mem = shard.memory_stats();
    let total_alloc = mem.total_allocated_bytes();
    let bytes_per_key = total_alloc as f64 / count as f64;
    let rss_delta = rss_after.saturating_sub(rss_before);
    let rss_per_key = rss_delta as f64 / count as f64;
    let replay_s = replay_elapsed.as_secs_f64();
    let stats = shard.stats();

    println!(
        "ownership_rust_phases_us pull={} wait={} decode_apply={} ack={} other={} total={}",
        pull_us,
        wait_us,
        apply_us,
        ack_us,
        replay_us.saturating_sub(pull_us + wait_us + apply_us + ack_us),
        replay_us
    );
    println!(
        "ownership_rust_memory key_entries={} key_slots={} intervals={} owners={} owner_slots={} agents={} addr_presence={} addr_slots={} wheel={} agent_keys={} sidecars={} total_alloc={} rss_delta={}",
        mem.key_entries_bytes,
        mem.key_slots_bytes,
        mem.intervals_bytes,
        mem.owners_bytes,
        mem.owner_slots_bytes,
        mem.agents_bytes,
        mem.addr_presence_bytes,
        mem.addr_slots_bytes,
        mem.wheel_bytes,
        mem.agent_keys_bytes,
        mem.sidecars_bytes,
        total_alloc,
        rss_delta
    );
    println!(
        "ownership_rust_result profile={} keys={} events={} replay_s={:.2} replay_gate={} events_per_s={:.0} lookup_keys_per_s={:.0} bytes_per_key_exact={:.1} rss_bytes_per_key={:.1} memory_gate={} owners={} dup_closes={} stale_reopens={}",
        profile.as_str(),
        count,
        events,
        replay_s,
        if replay_s <= 120.0 {
            "within"
        } else {
            "exceeded"
        },
        events as f64 / replay_s.max(0.000_001),
        lookup_total as f64 / lookup_elapsed.max(0.000_001),
        bytes_per_key,
        rss_per_key,
        if bytes_per_key <= 200.0 {
            "within"
        } else {
            "exceeded"
        },
        shard.owner_count(),
        stats.duplicate_closes,
        stats.stale_reopens_ignored
    );

    assert_eq!(stats.duplicate_closes, 1);
    assert_eq!(stats.stale_reopens_ignored, 1);
    if count == 2_500_000 {
        assert!(replay_s <= 120.0, "replay gate exceeded: {replay_s:.2} s");
        assert!(
            bytes_per_key <= 200.0,
            "memory gate exceeded: {bytes_per_key:.1} B/key"
        );
    }

    conn.unsubscribe(sid);
    drop(conn);
    broker.shutdown();
}
