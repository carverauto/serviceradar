use super::{NATS_MSG_ID_HEADER, build_trap_headers};
use loom::sync::{Arc, atomic::AtomicU64};
use loom::thread;
use std::collections::BTreeSet;

// Exercise the production sequence with Loom's atomic counter.
mod sequence {
    include!("sequence.rs");
}

#[test]
fn concurrent_batches_get_distinct_ids_and_retries_keep_their_id() {
    loom::model(|| {
        let counter = Arc::new(AtomicU64::new(1));
        let workers = [counter.clone(), counter].map(|counter| {
            thread::spawn(move || {
                let first = sequence::issue("test", &counter);
                let headers = build_trap_headers(&first);
                thread::yield_now();
                let second = sequence::issue("test", &counter);
                let retry = build_trap_headers(&first);
                assert_eq!(headers.get(NATS_MSG_ID_HEADER).unwrap().as_str(), first);
                assert_eq!(
                    headers.get(NATS_MSG_ID_HEADER),
                    retry.get(NATS_MSG_ID_HEADER)
                );
                assert!(first < second);
                [first, second]
            })
        });
        let ids: BTreeSet<_> = workers
            .into_iter()
            .flat_map(|worker| worker.join().unwrap())
            .collect();
        assert_eq!(ids, (1..=4).map(|n| format!("trapd-test-{n}")).collect());
    });
}
