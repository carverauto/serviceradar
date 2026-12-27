//! Configuration types for pull consumers and fenced block leases.

use std::time::Duration;

use crate::{PullError, Result};

/// Default NATS KV bucket holding fenced block leases (design D4).
pub const DEFAULT_LEASE_BUCKET: &str = "telemetry_block_leases";

/// Default retry backoff ladder for transient store failures (#7833).
pub fn default_retry_backoff_schedule() -> Vec<Duration> {
    vec![
        Duration::from_millis(100),
        Duration::from_millis(500),
        Duration::from_secs(2),
        Duration::from_secs(5),
        Duration::from_secs(15),
        Duration::from_secs(30),
    ]
}

/// Configuration for a bind-only JetStream pull consumer session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PullConfig {
    /// Maximum number of messages requested in a single pull and held in flight.
    pub max_messages: usize,
    /// Maximum total bytes requested in a single pull and held in flight.
    pub max_bytes: usize,
    /// Server-side expiry for each long-poll pull request.
    pub expires: Duration,
    /// Idle heartbeat interval requested on each long-poll pull.
    /// Automatically clamped to at most `expires / 2`.
    pub idle_heartbeat: Duration,
    /// Interval at which `+WPI` progress heartbeats are sent for held messages.
    pub in_progress_interval: Duration,
    /// Capped backoff ladder used for transient-failure `-NAK` delays (#7833).
    pub retry_backoff_schedule: Vec<Duration>,
    /// Initial delay when retrying a missing stream or durable bind.
    pub bind_retry_initial: Duration,
    /// Maximum delay when retrying a missing stream or durable bind.
    pub bind_retry_max: Duration,
    /// When `true`, retry `-NAK` uses no delay (used for streams such as
    /// exposure snapshots whose pages wait for each other, #7833).
    pub immediate_retry: bool,
}

impl Default for PullConfig {
    fn default() -> Self {
        Self {
            max_messages: 256,
            max_bytes: 4 * 1024 * 1024,
            expires: Duration::from_secs(5),
            idle_heartbeat: Duration::from_secs(1),
            in_progress_interval: Duration::from_secs(2),
            retry_backoff_schedule: default_retry_backoff_schedule(),
            bind_retry_initial: Duration::from_millis(100),
            bind_retry_max: Duration::from_secs(10),
            immediate_retry: false,
        }
    }
}

/// Pull request dimensions after clamping against caller free capacity and
/// server-advertised consumer limits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EffectivePull {
    pub batch: usize,
    pub max_bytes: usize,
    pub expires: Duration,
    pub idle_heartbeat: Duration,
}

impl PullConfig {
    /// Validates invariants required before binding or issuing pulls.
    pub fn validate(&self) -> Result<()> {
        if self.max_messages == 0 {
            return Err(PullError::InvalidConfig(
                "max_messages must be greater than zero".to_string(),
            ));
        }
        if self.max_bytes == 0 {
            return Err(PullError::InvalidConfig(
                "max_bytes must be greater than zero".to_string(),
            ));
        }
        if self.expires.is_zero() {
            return Err(PullError::InvalidConfig(
                "expires must be greater than zero".to_string(),
            ));
        }
        if self.in_progress_interval.is_zero() {
            return Err(PullError::InvalidConfig(
                "in_progress_interval must be greater than zero".to_string(),
            ));
        }
        if self.bind_retry_initial.is_zero() {
            return Err(PullError::InvalidConfig(
                "bind_retry_initial must be greater than zero".to_string(),
            ));
        }
        if self.bind_retry_max < self.bind_retry_initial {
            return Err(PullError::InvalidConfig(
                "bind_retry_max must be >= bind_retry_initial".to_string(),
            ));
        }
        Ok(())
    }

    /// Returns the retry `-NAK` delay for a zero-based transient failure attempt.
    ///
    /// - When [`Self::immediate_retry`] is `true`, always returns `Duration::ZERO`.
    /// - When [`Self::retry_backoff_schedule`] is empty, returns `Duration::ZERO`.
    /// - Otherwise returns `schedule[attempt.min(schedule.len() - 1)]`, capping
    ///   at the last configured duration so retries continue indefinitely without
    ///   terminating the delivery (#7833).
    pub fn retry_delay(&self, attempt: u32) -> Duration {
        if self.immediate_retry {
            return Duration::ZERO;
        }
        let Some(last) = self.retry_backoff_schedule.last() else {
            return Duration::ZERO;
        };
        let idx = (attempt as usize).min(self.retry_backoff_schedule.len() - 1);
        self.retry_backoff_schedule
            .get(idx)
            .copied()
            .unwrap_or(*last)
    }

    /// Computes the next capped exponential backoff delay for bind retries.
    pub fn next_bind_backoff(&self, current: Duration) -> Duration {
        let base = current.max(self.bind_retry_initial);
        base.saturating_mul(2).min(self.bind_retry_max)
    }

    /// Computes effective pull request parameters clamped by:
    /// - this config's `max_messages` / `max_bytes` / `expires` / `idle_heartbeat`
    /// - the caller's available free buffer (`free_messages`, `free_bytes`)
    /// - the consumer's server limits (`max_batch`, `max_bytes`, `max_expires`,
    ///   where `0` or negative means unlimited)
    ///
    /// Returns `None` when no capacity is available to issue a pull.
    pub fn effective_pull_params(
        &self,
        free_messages: usize,
        free_bytes: usize,
        consumer_max_batch: i64,
        consumer_max_bytes: i64,
        consumer_max_expires: Duration,
    ) -> Option<EffectivePull> {
        let mut batch = self.max_messages.min(free_messages);
        if let Ok(limit) = usize::try_from(consumer_max_batch)
            && limit > 0
        {
            batch = batch.min(limit);
        }

        let mut max_bytes = self.max_bytes.min(free_bytes);
        if let Ok(limit) = usize::try_from(consumer_max_bytes)
            && limit > 0
        {
            max_bytes = max_bytes.min(limit);
        }

        if batch == 0 || max_bytes == 0 {
            return None;
        }

        let expires = if consumer_max_expires.is_zero() {
            self.expires
        } else {
            self.expires.min(consumer_max_expires)
        };

        let half_expires = expires / 2;
        let idle_heartbeat = self.idle_heartbeat.min(half_expires);

        Some(EffectivePull {
            batch,
            max_bytes,
            expires,
            idle_heartbeat,
        })
    }
}

/// Configuration for the NATS KV-backed fenced block lease holder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeaseConfig {
    /// KV bucket name (defaults to [`DEFAULT_LEASE_BUCKET`]).
    pub bucket: String,
    /// Unique identifier for the lease holder (e.g., pod/worker id).
    pub owner_id: String,
    /// Lease duration granted on acquire or renewal.
    pub ttl: Duration,
    /// Recommended renewal cadence for active leases.
    pub renew_interval: Duration,
}

impl LeaseConfig {
    /// Creates a lease configuration with default bucket and timing values.
    pub fn new(owner_id: impl Into<String>) -> Self {
        Self {
            bucket: DEFAULT_LEASE_BUCKET.to_string(),
            owner_id: owner_id.into(),
            ttl: Duration::from_secs(15),
            renew_interval: Duration::from_secs(5),
        }
    }

    /// Validates invariants required before binding the lease bucket.
    pub fn validate(&self) -> Result<()> {
        if self.bucket.is_empty() {
            return Err(PullError::InvalidConfig(
                "lease bucket name must not be empty".to_string(),
            ));
        }
        if self.owner_id.is_empty() {
            return Err(PullError::InvalidConfig(
                "lease owner_id must not be empty".to_string(),
            ));
        }
        if self.ttl.is_zero() {
            return Err(PullError::InvalidConfig(
                "lease ttl must be greater than zero".to_string(),
            ));
        }
        if self.renew_interval.is_zero() {
            return Err(PullError::InvalidConfig(
                "lease renew_interval must be greater than zero".to_string(),
            ));
        }
        if self.renew_interval >= self.ttl {
            return Err(PullError::InvalidConfig(
                "lease renew_interval must be shorter than ttl".to_string(),
            ));
        }
        Ok(())
    }
}
