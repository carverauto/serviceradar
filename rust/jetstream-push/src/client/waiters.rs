// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Preallocated waiter table for concurrent `wait_capacity` callers.

use std::task::Waker;

const MIN_PREALLOCATED_WAITERS: usize = 64;

struct CapacityWaiter {
    active: bool,
    needed_write_bytes: usize,
    waker: Option<Waker>,
}

impl CapacityWaiter {
    fn empty() -> Self {
        Self {
            active: false,
            needed_write_bytes: 0,
            waker: None,
        }
    }
}

pub(super) struct CapacityWaiterTable {
    entries: Box<[CapacityWaiter]>,
    active_count: usize,
    waker_count: usize,
}

impl CapacityWaiterTable {
    pub(super) fn new(preallocated: usize) -> Self {
        let cap = preallocated.max(MIN_PREALLOCATED_WAITERS);
        let entries = (0..cap)
            .map(|_| CapacityWaiter::empty())
            .collect::<Vec<_>>()
            .into_boxed_slice();
        Self {
            entries,
            active_count: 0,
            waker_count: 0,
        }
    }

    #[inline]
    pub(super) fn has_wakers(&self) -> bool {
        self.waker_count > 0
    }

    pub(super) fn register(&mut self, needed_write_bytes: usize) -> Option<usize> {
        if self.active_count >= self.entries.len() {
            return None;
        }
        for (idx, entry) in self.entries.iter_mut().enumerate() {
            if !entry.active {
                entry.active = true;
                entry.needed_write_bytes = needed_write_bytes;
                entry.waker = None;
                self.active_count += 1;
                return Some(idx);
            }
        }
        None
    }

    pub(super) fn unregister(&mut self, id: usize) {
        let Some(entry) = self.entries.get_mut(id) else {
            return;
        };
        if !entry.active {
            return;
        }
        entry.active = false;
        entry.needed_write_bytes = 0;
        if entry.waker.take().is_some() {
            self.waker_count -= 1;
        }
        self.active_count -= 1;
    }

    pub(super) fn set_waker(&mut self, id: usize, waker: &Waker) {
        let Some(entry) = self.entries.get_mut(id) else {
            return;
        };
        if !entry.active {
            return;
        }
        match &entry.waker {
            Some(existing) if existing.will_wake(waker) => {}
            Some(_) => entry.waker = Some(waker.clone()),
            None => {
                entry.waker = Some(waker.clone());
                self.waker_count += 1;
            }
        }
    }

    pub(super) fn clear_waker(&mut self, id: usize) {
        let Some(entry) = self.entries.get_mut(id) else {
            return;
        };
        if entry.active && entry.waker.take().is_some() {
            self.waker_count -= 1;
        }
    }

    pub(super) fn wake_slot(&mut self, id: usize) -> bool {
        let Some(entry) = self.entries.get_mut(id) else {
            return false;
        };
        if entry.active
            && let Some(waker) = entry.waker.take()
        {
            self.waker_count -= 1;
            waker.wake();
            return true;
        }
        false
    }

    pub(super) fn wake_one(&mut self) -> bool {
        if self.waker_count == 0 {
            return false;
        }
        for entry in &mut self.entries {
            if entry.active
                && let Some(waker) = entry.waker.take()
            {
                self.waker_count -= 1;
                waker.wake();
                return true;
            }
        }
        false
    }

    pub(super) fn wake_where(&mut self, mut pred: impl FnMut(usize) -> bool) {
        if self.waker_count == 0 {
            return;
        }
        for entry in &mut self.entries {
            if entry.active
                && pred(entry.needed_write_bytes)
                && let Some(waker) = entry.waker.take()
            {
                self.waker_count -= 1;
                waker.wake();
                if self.waker_count == 0 {
                    break;
                }
            }
        }
    }

    pub(super) fn wake_all(&mut self) {
        if self.waker_count == 0 {
            return;
        }
        for entry in &mut self.entries {
            if entry.active
                && let Some(waker) = entry.waker.take()
            {
                self.waker_count -= 1;
                waker.wake();
                if self.waker_count == 0 {
                    break;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{CapacityWaiterTable, MIN_PREALLOCATED_WAITERS};

    #[test]
    fn waiter_table_bounds_registrations_without_growing() {
        let mut table = CapacityWaiterTable::new(2);
        let mut ids = Vec::with_capacity(MIN_PREALLOCATED_WAITERS);
        for i in 0..MIN_PREALLOCATED_WAITERS {
            ids.push(table.register(i).expect("within fixed capacity"));
        }
        assert_eq!(table.register(999), None);
        table.unregister(ids[0]);
        assert_eq!(table.register(42), Some(ids[0]));
        assert_eq!(table.register(43), None);
    }
}
