use super::{Config, Duration, Instant, Mutex, PublishBudget, Result};

pub(super) fn reserve(
    shared: &Mutex<PublishBudget>,
    bytes: u64,
    config: &Config,
    clock: impl FnOnce() -> Instant,
) -> Result<Duration> {
    let mut budget = shared.lock().unwrap_or_else(|e| e.into_inner());
    budget.admit(bytes, config, clock())
}
