use super::super::CoreWorker;
use super::{BlockLeaseClient, Instant, LeaseManager};
use tracing::warn;

impl LeaseManager {
    pub(super) fn balance(&mut self, active: &[(String, u128)]) -> Vec<u16> {
        self.draining.clear();
        let mut desired = Vec::new();
        for &id in &self.assigned_blocks {
            let bit = 1u128 << id;
            let mut eligible = active.iter().filter(|(_, mask)| mask & bit != 0);
            let group = active.iter().fold(u128::MAX, |bits, (_, mask)| {
                bits & if mask & bit != 0 { *mask } else { !mask }
            });
            let ordinal = (group & (bit - 1)).count_ones() as usize;
            let index = ordinal * eligible.clone().count() / group.count_ones() as usize;
            if eligible
                .nth(index)
                .is_some_and(|(owner, _)| owner == &self.replica)
            {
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
            let wait = leases.maintenance_wait();
            if wait.is_zero() {
                break;
            }
            let id = leases.draining[index];
            let busy = self.bindings.iter().enumerate().any(|(bi, b)| {
                b.lease_block_id == Some(id)
                    && (!b.pending_acks.is_empty()
                        || self.held.keys().any(|&(binding, _)| binding == bi)
                        || b.session.as_ref().is_some_and(|s| {
                            s.capacity().has_active_pull()
                                || s.buffered_usage().0 != 0
                                || s.capacity().in_flight_messages() != 0
                        }))
            });
            if busy {
                continue;
            }
            leases.draining.swap_remove(index);
            for binding in self
                .bindings
                .iter_mut()
                .filter(|b| b.lease_block_id == Some(id))
            {
                binding.unbind(Instant::now());
            }
            if let Some(lease) = leases.held.remove(&id) {
                let release = client.release_handoff(&lease, Default::default());
                let result = super::super::acks::with_progress(
                    &mut self.bindings,
                    Instant::now() + wait,
                    tokio::time::timeout(wait, release),
                )
                .await;
                if !matches!(result, Ok(Ok(()))) {
                    warn!(block_id = id, "block lease handoff failed");
                }
            }
        }
        leases.publish_metric(&self.metrics);
    }
}

#[tokio::test]
async fn shutdown_interrupts_stalled_lease_io() {
    let (tx, mut rx) = tokio::sync::watch::channel(false);
    let stalled = async {
        tx.send(true).unwrap();
        std::future::pending::<()>().await;
    };
    let budget = std::time::Duration::from_millis(100);
    assert!(
        !tokio::time::timeout(budget, super::maintain(&mut rx, stalled))
            .await
            .unwrap()
    );
}
