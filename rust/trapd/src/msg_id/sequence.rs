use super::AtomicU64;
use std::sync::atomic::Ordering;

pub(super) fn issue(instance: &str, counter: &AtomicU64) -> String {
    let seq = counter.fetch_add(1, Ordering::Relaxed);
    format!("trapd-{instance}-{seq}")
}
