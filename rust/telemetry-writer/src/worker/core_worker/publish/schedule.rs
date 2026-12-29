// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

use std::cmp::Ordering;
use std::collections::hash_map::Entry;
use std::collections::{BinaryHeap, HashMap, HashSet, VecDeque};
use std::sync::Arc;
use std::time::Instant;

use super::queue::{PendingPublish, PubKind};

struct Due(PendingPublish);

impl Ord for Due {
    fn cmp(&self, other: &Self) -> Ordering {
        other.0.next_attempt_at.cmp(&self.0.next_attempt_at)
    }
}

impl PartialOrd for Due {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Due {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other).is_eq()
    }
}

impl Eq for Due {}

pub(super) struct Schedule {
    ready: VecDeque<PendingPublish>,
    retries: BinaryHeap<Due>,
    spare: Vec<VecDeque<PendingPublish>>,
    followers: HashMap<Arc<String>, VecDeque<PendingPublish>>,
    waiting: HashMap<u32, (PendingPublish, VecDeque<PendingPublish>)>,
    stores: HashSet<u32>,
    republishes: HashMap<u32, usize>,
    pub(super) pending: usize,
    pub(super) bytes: usize,
}

impl Schedule {
    pub(super) fn new(capacity: usize) -> Self {
        Self {
            ready: VecDeque::with_capacity(capacity),
            retries: BinaryHeap::new(),
            spare: Vec::new(),
            followers: HashMap::with_capacity(capacity),
            waiting: HashMap::with_capacity(capacity),
            stores: HashSet::with_capacity(capacity),
            republishes: HashMap::new(),
            pending: 0,
            bytes: 0,
        }
    }

    pub(super) fn push(&mut self, item: PendingPublish) {
        self.pending += 1;
        self.bytes += item.payload_len();
        match item.kind {
            PubKind::Deferred
            | PubKind::DeferredState {
                waiting_store: true,
            } => {
                self.stores.insert(item.msg_idx);
            }
            PubKind::Republish => *self.republishes.entry(item.msg_idx).or_default() += 1,
            _ => {}
        }
        if let Some(key) = &item.order_key {
            if let Some(queue) = self.followers.get_mut(key) {
                if queue.capacity() == 0 {
                    *queue = self.spare.pop().unwrap_or_default();
                }
                queue.push_back(item);
                return;
            }
            self.followers.insert(key.clone(), VecDeque::new());
        }
        self.schedule_head(item);
    }

    fn schedule_head(&mut self, mut item: PendingPublish) {
        let id = item.msg_idx;
        match item.kind {
            PubKind::Deferred if !self.stores.contains(&id) => item.kind = PubKind::Candidate,
            PubKind::DeferredState { .. }
                if !self.stores.contains(&id) && !self.republishes.contains_key(&id) =>
            {
                item.kind = PubKind::DeferredState {
                    waiting_store: false,
                };
            }
            PubKind::DeferredState { .. } | PubKind::Deferred => {
                match self.waiting.entry(id) {
                    Entry::Occupied(mut entry) => {
                        let rest = &mut entry.get_mut().1;
                        if rest.capacity() == 0 {
                            *rest = self.spare.pop().unwrap_or_default();
                        }
                        rest.push_back(item);
                    }
                    Entry::Vacant(entry) => {
                        entry.insert((item, VecDeque::new()));
                    }
                }
                return;
            }
            _ => {}
        }
        self.ready.push_back(item);
    }

    pub(super) fn release_store(&mut self, id: u32) {
        if self.stores.remove(&id) {
            self.wake(id);
        }
    }

    fn wake(&mut self, id: u32) {
        if let Some((first, mut rest)) = self.waiting.remove(&id) {
            self.schedule_head(first);
            for item in rest.drain(..) {
                self.schedule_head(item);
            }
            if rest.capacity() > 0 {
                self.spare.push(rest);
            }
        }
    }

    pub(super) fn complete(&mut self, item: &PendingPublish) {
        self.pending -= 1;
        self.bytes -= item.payload_len();
        let id = item.msg_idx;
        if item.kind == PubKind::Republish {
            let count = self.republishes.get_mut(&id).unwrap();
            *count -= 1;
            if *count == 0 {
                self.republishes.remove(&id);
                if !self.stores.contains(&id) {
                    self.wake(id);
                }
            }
        }
        if let Some(key) = &item.order_key {
            self.advance(key);
        }
    }

    fn advance(&mut self, key: &Arc<String>) {
        let mut queue = self.followers.remove(key).unwrap();
        if let Some(next) = queue.pop_front() {
            self.followers
                .insert(next.order_key.clone().unwrap(), queue);
            self.schedule_head(next);
        } else if queue.capacity() > 0 {
            self.spare.push(queue);
        }
    }

    pub(super) fn cancel(&mut self, id: u32, mut heads: Vec<Arc<String>>) {
        self.stores.remove(&id);
        self.republishes.remove(&id);
        for queue in self.followers.values_mut() {
            let before = queue.len();
            queue.retain(|item| {
                if item.msg_idx != id {
                    return true;
                }
                self.bytes -= item.payload_len();
                false
            });
            self.pending -= before - queue.len();
        }
        if let Some((first, rest)) = self.waiting.remove(&id) {
            self.pending -= 1 + rest.len();
            self.bytes -=
                first.payload_len() + rest.iter().map(PendingPublish::payload_len).sum::<usize>();
            heads.extend(first.order_key);
            heads.extend(rest.into_iter().filter_map(|item| item.order_key));
        }
        let mut keep = |item: &PendingPublish| {
            if item.msg_idx != id {
                return true;
            }
            self.pending -= 1;
            self.bytes -= item.payload_len();
            heads.extend(item.order_key.clone());
            false
        };
        self.ready.retain(&mut keep);
        self.retries.retain(|entry| keep(&entry.0));
        for key in heads {
            self.advance(&key);
        }
    }

    pub(super) fn retry(&mut self, item: PendingPublish) {
        self.retries.push(Due(item));
    }

    pub(super) fn next(&self) -> Option<Instant> {
        self.ready
            .front()
            .map(|item| item.next_attempt_at)
            .into_iter()
            .chain(self.retries.peek().map(|entry| entry.0.next_attempt_at))
            .min()
    }

    pub(super) fn pop_due(&mut self, now: Instant) -> Option<PendingPublish> {
        if self
            .retries
            .peek()
            .is_some_and(|entry| entry.0.next_attempt_at <= now)
        {
            return self.retries.pop().map(|entry| entry.0);
        }
        self.ready
            .front()
            .filter(|item| item.next_attempt_at <= now)?;
        self.ready.pop_front()
    }
}
