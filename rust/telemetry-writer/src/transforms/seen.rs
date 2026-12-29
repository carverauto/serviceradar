use std::collections::{HashMap, HashSet};

#[derive(Default)]
pub struct StagedKeys {
    keys: Vec<u64>,
    index: HashSet<u64>,
}

impl StagedKeys {
    pub(super) fn with_capacity(cap: usize) -> Self {
        Self {
            keys: Vec::with_capacity(cap),
            index: HashSet::with_capacity(cap),
        }
    }

    pub(super) fn insert(&mut self, key: u64) -> bool {
        if !self.index.insert(key) {
            return false;
        }
        self.keys.push(key);
        true
    }

    pub(super) fn clear(&mut self) {
        self.keys.clear();
        self.index.clear();
    }

    pub(crate) fn truncate(&mut self, len: usize) {
        for key in self.keys.drain(len..) {
            self.index.remove(&key);
        }
    }
}

impl std::ops::Deref for StagedKeys {
    type Target = [u64];

    fn deref(&self) -> &[u64] {
        &self.keys
    }
}

#[derive(Default)]
pub struct PendingSeenKeys {
    pending: HashMap<u32, (u32, Vec<u64>)>,
    free: Vec<Vec<u64>>,
}

impl PendingSeenKeys {
    pub fn stage(&mut self, id: u32, count: u32, keys: &mut StagedKeys) {
        if count == 0 || keys.is_empty() {
            keys.clear();
            return;
        }
        let mut slot = self
            .free
            .pop()
            .unwrap_or_else(|| Vec::with_capacity(keys.keys.capacity()));
        slot.clear();
        std::mem::swap(&mut keys.keys, &mut slot);
        keys.index.clear();
        if let Some((_, old)) = self.pending.insert(id, (count, slot)) {
            self.free.push(old);
        }
    }

    pub fn ack(&mut self, id: u32) {
        if let Some((remaining, keys)) = self.pending.get_mut(&id) {
            *remaining -= 1;
            if *remaining == 0 {
                super::commit_seen_keys(keys);
                self.cancel(id);
            }
        }
    }

    pub(crate) fn cancel(&mut self, id: u32) {
        if let Some((_, keys)) = self.pending.remove(&id) {
            self.free.push(keys);
        }
    }
}
