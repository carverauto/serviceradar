use super::{BlockLeaseClient, Instant, LeaseManager};
use tracing::warn;
use super::super::CoreWorker;

impl LeaseManager {
    pub(super) fn balance(&mut self, active: &[String]) -> Vec<u16> {
        let rank = active.binary_search(&self.replica).expect("registered replica");
        let boundary = |i: usize| (i * self.blocks.len()).div_ceil(active.len());
        let share = &self.blocks[boundary(rank)..boundary(rank + 1)];
        self.draining.clear();
        let mut desired = Vec::new();
        for &id in &self.assigned_blocks {
            if share.binary_search(&id).is_ok() {
                desired.push(id);
            } else if self.held.contains_key(&id) && self.draining.len() < 32 {
                self.draining.push(id);
            }
        }
        desired
    }

    pub(in crate::worker::core_worker) fn draining(&self, block: u16) -> bool {
        self.draining.contains(&block)
    }
}

impl CoreWorker {
    pub(in crate::worker::core_worker) async fn handoff_drained(&mut self) {
        let leases = &mut self.leases;
        if leases.draining.is_empty() {
            return;
        }
        let Some(client) = &leases.client else { return };
        for index in (0..leases.draining.len()).rev() {
            let id = leases.draining[index];
            let busy = self.bindings.iter().enumerate().any(|(bi, b)| {
                b.lease_block_id == Some(id) && (!b.pending_acks.is_empty()
                    || self.held.keys().any(|&(binding, _)| binding == bi)
                    || b.session.as_ref().is_some_and(|s| {
                        s.capacity().has_active_pull() || s.buffered_usage().0 != 0
                            || s.capacity().in_flight_messages() != 0
                    }))
            });
            if busy {
                continue;
            }
            leases.draining.swap_remove(index);
            for binding in self.bindings.iter_mut().filter(|b| b.lease_block_id == Some(id)) {
                binding.unbind(Instant::now());
            }
            if let Some(lease) = leases.held.remove(&id)
                && let Err(err) = client.release_handoff(&lease).await
            {
                warn!(block_id = id, error = %err, "block lease handoff failed");
            }
        }
        leases.publish_metric(&self.metrics);
    }
}
