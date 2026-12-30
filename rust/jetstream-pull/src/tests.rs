//! Unit tests for capacity accounting, partial-pull settlement, retry backoff,
//! cumulative ack planning, `DlqPubAckProof` gating, and fencing tokens.

mod ack_planning;
mod in_flight;

use std::time::{Duration, Instant};

use crate::config::{LeaseConfig, PullConfig};
use crate::consumer::{PullCapacity, PullSettlementReason};
use crate::lease::{BlockLease, BlockLeaseRecord, FencingGuard, block_lease_key};

#[test]
fn pull_config_validation_and_clamping() {
    let cfg = PullConfig::default();
    assert!(cfg.validate().is_ok());

    // Clamps to caller free capacity and consumer limits, and enforces
    // idle_heartbeat <= expires / 2.
    let eff = cfg
        .effective_pull_params(50, 1024, 32, 2048, Duration::from_millis(800))
        .expect("capacity available");
    assert_eq!(eff.batch, 32);
    assert_eq!(eff.max_bytes, 1024);
    assert_eq!(eff.expires, Duration::from_millis(800));
    assert_eq!(eff.idle_heartbeat, Duration::from_millis(400));

    // Zero free capacity returns None.
    assert!(
        cfg.effective_pull_params(0, 1024, 100, 1024, Duration::from_secs(5))
            .is_none()
    );
    assert!(
        cfg.effective_pull_params(10, 0, 100, 1024, Duration::from_secs(5))
            .is_none()
    );

    let mut invalid = cfg.clone();
    invalid.max_messages = 0;
    assert!(invalid.validate().is_err());

    let mut invalid_bind = cfg;
    invalid_bind.bind_retry_initial = Duration::from_secs(5);
    invalid_bind.bind_retry_max = Duration::from_secs(1);
    assert!(invalid_bind.validate().is_err());
}

#[test]
fn retry_backoff_ladder_caps_and_supports_immediate_retry() {
    let cfg = PullConfig {
        retry_backoff_schedule: vec![
            Duration::from_millis(100),
            Duration::from_millis(500),
            Duration::from_secs(2),
        ],
        immediate_retry: false,
        ..Default::default()
    };
    assert_eq!(cfg.retry_delay(0), Duration::from_millis(100));
    assert_eq!(cfg.retry_delay(1), Duration::from_millis(500));
    assert_eq!(cfg.retry_delay(2), Duration::from_secs(2));
    // Past end stays capped — never panics or terminates delivery (#7833).
    assert_eq!(cfg.retry_delay(100), Duration::from_secs(2));

    let immediate = PullConfig {
        immediate_retry: true,
        ..cfg.clone()
    };
    assert_eq!(immediate.retry_delay(0), Duration::ZERO);
    assert_eq!(immediate.retry_delay(50), Duration::ZERO);

    let empty = PullConfig {
        retry_backoff_schedule: vec![],
        immediate_retry: false,
        ..cfg
    };
    assert_eq!(empty.retry_delay(0), Duration::ZERO);
}

#[test]
fn partial_pull_settlement_releases_all_remaining_capacity() {
    let now = Instant::now();
    let mut cap = PullCapacity::new(64, 64 * 1024);

    cap.begin_pull(
        64,
        64 * 1024,
        Duration::from_secs(5),
        Duration::from_secs(1),
        now,
    )
    .unwrap();
    assert_eq!(cap.free_messages(), 0);
    assert_eq!(cap.free_bytes(), 0);

    // 3 messages arrive (100 bytes each); pull stays open.
    for i in 0..3 {
        let settled = cap.record_message(100, now + Duration::from_millis(i));
        assert!(settled.is_none());
    }
    assert_eq!(cap.in_flight_messages(), 3);
    assert_eq!(cap.in_flight_bytes(), 300);
    assert_eq!(cap.free_messages(), 0);

    // Settle the partial pull (#7812): all 61 remaining messages and
    // remaining bytes must return to free capacity immediately.
    let settlement = cap
        .settle_active_pull(PullSettlementReason::ServerTimeout)
        .expect("pull settled");
    assert_eq!(settlement.requested_messages, 64);
    assert_eq!(settlement.received_messages, 3);
    assert_eq!(settlement.released_messages, 61);
    assert_eq!(settlement.received_bytes, 300);
    assert_eq!(settlement.released_bytes, 64 * 1024 - 300);

    assert!(!cap.has_active_pull());
    assert_eq!(cap.free_messages(), 61);
    assert_eq!(cap.free_bytes(), 64 * 1024 - 300);

    // Release in-flight messages.
    for _ in 0..3 {
        cap.release_in_flight(100);
    }
    assert_eq!(cap.free_messages(), 64);
    assert_eq!(cap.free_bytes(), 64 * 1024);
}

#[test]
fn pull_capacity_auto_settles_on_batch_and_byte_budget() {
    let now = Instant::now();
    let mut cap = PullCapacity::new(10, 500);
    cap.begin_pull(2, 500, Duration::from_secs(5), Duration::from_secs(1), now)
        .unwrap();
    assert!(cap.record_message(100, now).is_none());
    let settled = cap.record_message(100, now).expect("batch complete");
    assert_eq!(settled.reason, PullSettlementReason::BatchComplete);
    assert_eq!(settled.released_bytes, 300);

    // Now test byte budget exhaustion before message count completes.
    cap.begin_pull(5, 250, Duration::from_secs(5), Duration::from_secs(1), now)
        .unwrap();
    let settled = cap.record_message(260, now).expect("byte budget filled");
    assert_eq!(settled.reason, PullSettlementReason::ByteBudgetExhausted);
    assert_eq!(settled.released_messages, 4);
    assert_eq!(settled.released_bytes, 0);
}

#[test]
fn pull_capacity_detects_expiry_and_missed_heartbeat() {
    let now = Instant::now();
    let mut cap = PullCapacity::new(10, 1024);
    cap.begin_pull(
        10,
        1024,
        Duration::from_secs(10),
        Duration::from_secs(1),
        now,
    )
    .unwrap();

    // Heartbeat keeps pull alive past initial heartbeat window.
    cap.record_heartbeat(now + Duration::from_millis(1500));
    assert!(cap.check_timeout(now + Duration::from_secs(2)).is_none());

    // Missing heartbeat beyond 2x interval + 250ms settles immediately.
    let settled = cap
        .check_timeout(now + Duration::from_millis(1500 + 2250))
        .expect("missed heartbeat settles pull");
    assert_eq!(settled.reason, PullSettlementReason::MissedHeartbeat);

    // Without heartbeats, local expiry settles the pull only after the grace window.
    let mut cap2 = PullCapacity::new(10, 1024);
    cap2.begin_pull(10, 1024, Duration::from_secs(2), Duration::ZERO, now)
        .unwrap();
    assert!(cap2.check_timeout(now + Duration::from_secs(2)).is_none());
    let settled = cap2
        .check_timeout(now + Duration::from_secs(2) + crate::capacity::EXPIRY_GRACE)
        .expect("expired pull settles");
    assert_eq!(settled.reason, PullSettlementReason::Expired);
}

#[test]
fn lease_helpers_and_fencing_guard() {
    assert_eq!(block_lease_key(0), "block.000");
    assert_eq!(block_lease_key(17), "block.017");
    assert_eq!(block_lease_key(127), "block.127");

    let cfg = LeaseConfig::new("writer-pod-0");
    assert!(cfg.validate().is_ok());

    let lease = BlockLease {
        block_id: 7,
        owner_id: "writer-pod-0".to_string(),
        fencing_token: 3,
        revision: 11,
        returned: Default::default(),
        expires_at_unix_ms: 5_000,
    };
    assert!(lease.verify_fence(3).is_ok());
    assert!(lease.verify_fence(4).is_err());
    assert!(lease.is_fenced_by(4));
    assert!(!lease.is_fenced_by(3));
    assert!(!lease.is_expired_at(4_999));
    assert!(lease.is_expired_at(5_000));

    let mut guard = FencingGuard::new();
    assert!(guard.check_and_advance(7, 2).is_ok());
    assert!(guard.check_and_advance(7, 2).is_ok());
    assert!(guard.check_and_advance(7, 3).is_ok());
    assert!(guard.check_and_advance(7, 2).is_err());
    assert_eq!(guard.highest_token(7), Some(3));

    let rec = BlockLeaseRecord {
        block_id: 7,
        owner_id: "writer-pod-0".to_string(),
        fencing_token: 3,
        acquired_at_unix_ms: 1_000,
        expires_at_unix_ms: 16_000,
        handoff_requested: false,
        returned: Default::default(),
    };
    let json = serde_json::to_vec(&rec).unwrap();
    let decoded: BlockLeaseRecord = serde_json::from_slice(&json).unwrap();
    assert_eq!(decoded, rec);
}
