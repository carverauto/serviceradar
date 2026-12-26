//! Per-dataset AIMD adaptive concurrency controller (design D5).

use crate::classify::LoadErrorClass;

/// Configuration bounds for [`AdaptiveAdmission`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AdmissionConfig {
    /// Minimum allowed concurrent loads for this dataset (always clamped >= 1).
    pub min_concurrency: usize,
    /// Maximum allowed concurrent loads for this dataset.
    pub max_concurrency: usize,
    /// Starting concurrency (clamped into `[min_concurrency, max_concurrency]`).
    pub initial_concurrency: usize,
    /// Consecutive successful loads under queue pressure before adding +1 concurrency.
    pub success_streak_to_increase: usize,
}

impl Default for AdmissionConfig {
    fn default() -> Self {
        Self {
            min_concurrency: 1,
            max_concurrency: 8,
            initial_concurrency: 2,
            success_streak_to_increase: 8,
        }
    }
}

/// Worker-local, lock-free AIMD admission controller for a single dataset.
#[derive(Debug, Clone)]
pub struct AdaptiveAdmission {
    min_concurrency: usize,
    max_concurrency: usize,
    success_streak_to_increase: usize,
    current_limit: usize,
    in_flight: usize,
    success_streak: usize,
}

impl AdaptiveAdmission {
    /// Creates a new controller with clamped bounds.
    #[must_use]
    pub fn new(config: AdmissionConfig) -> Self {
        let min = config.min_concurrency.max(1);
        let max = config.max_concurrency.max(min);
        let initial = config.initial_concurrency.clamp(min, max);
        let streak = config.success_streak_to_increase.max(1);
        Self {
            min_concurrency: min,
            max_concurrency: max,
            success_streak_to_increase: streak,
            current_limit: initial,
            in_flight: 0,
            success_streak: 0,
        }
    }

    /// Current allowed in-flight load limit.
    #[must_use]
    pub fn current_limit(&self) -> usize {
        self.current_limit
    }

    /// Number of loads currently holding a slot.
    #[must_use]
    pub fn in_flight(&self) -> usize {
        self.in_flight
    }

    /// Current consecutive success count since the last limit adjustment or failure.
    #[must_use]
    pub fn success_streak(&self) -> usize {
        self.success_streak
    }

    /// Returns `true` when another load may be admitted immediately.
    #[must_use]
    pub fn can_acquire(&self) -> bool {
        self.in_flight < self.current_limit
    }

    /// Acquires one in-flight slot if below `current_limit`.
    pub fn try_acquire(&mut self) -> bool {
        if self.in_flight < self.current_limit {
            self.in_flight += 1;
            true
        } else {
            false
        }
    }

    /// Updates limits from a newly configured [`AdmissionConfig`] without resetting `in_flight`.
    pub fn update_config(&mut self, config: AdmissionConfig) {
        self.min_concurrency = config.min_concurrency.max(1);
        self.max_concurrency = config.max_concurrency.max(self.min_concurrency);
        self.success_streak_to_increase = config.success_streak_to_increase.max(1);
        self.current_limit = self
            .current_limit
            .clamp(self.min_concurrency, self.max_concurrency);
    }

    /// Releases a slot after a committed load.
    ///
    /// Concurrency increases by 1 only when `queue_pressure` is `true` and
    /// `success_streak_to_increase` consecutive successes have occurred.
    pub fn release_success(&mut self, queue_pressure: bool) {
        self.in_flight = self.in_flight.saturating_sub(1);
        if queue_pressure {
            self.success_streak += 1;
            if self.success_streak >= self.success_streak_to_increase {
                if self.current_limit < self.max_concurrency {
                    self.current_limit += 1;
                }
                self.success_streak = 0;
            }
        }
    }

    /// Releases a slot after a failure classified as `class`.
    ///
    /// `Overload` halves concurrency (clamped to `min_concurrency`).
    /// `Transient` and `DataError` reset the streak without shrinking concurrency.
    pub fn release_error(&mut self, class: LoadErrorClass) {
        self.in_flight = self.in_flight.saturating_sub(1);
        self.success_streak = 0;
        if class == LoadErrorClass::Overload {
            self.current_limit = (self.current_limit / 2).max(self.min_concurrency);
        }
    }
}
