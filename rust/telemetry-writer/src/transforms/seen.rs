use std::collections::HashMap;

#[derive(Default)]
pub struct PendingSeenKeys {
    pending: HashMap<u32, (u32, Vec<u64>)>,
    free: Vec<Vec<u64>>,
}

impl PendingSeenKeys {
    pub fn stage(&mut self, id: u32, count: u32, keys: &mut Vec<u64>) {
        if count == 0 || keys.is_empty() {
            keys.clear();
            return;
        }
        let mut slot = self.free.pop().unwrap_or_else(|| Vec::with_capacity(keys.capacity()));
        slot.clear();
        std::mem::swap(keys, &mut slot);
        self.pending.insert(id, (count, slot));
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
