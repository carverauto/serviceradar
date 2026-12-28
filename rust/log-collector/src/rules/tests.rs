use super::*;
use std::sync::Mutex;
use tokio::sync::mpsc;
use tokio::time::Instant;

// The bundles and digests `rust/zen-normalize` and core's publisher both
// assert for this content.
const TWO_RULES: &str = "sha256:578cb4621ff7758cbcec93bfcb0208ddce0a52cb01011eb5b28f15332d4d70b4";
const NO_RULES: &str = "sha256:11f468c88fd9041ba1b94ae65bbb4b04cf2d8f690b8d1d62f99f4689ccfc961b";
const KEY: &str = "zen/rulesets/events/logs.syslog.json";

fn bundle(rules: &str, digest: &str) -> Vec<u8> {
    format!(
        r#"{{"schema":"serviceradar.zen.ruleset.v1","stream_name":"events","subject":"logs.syslog","rules":[{rules}],"digest":"{digest}"}}"#
    )
    .into_bytes()
}

fn two_rules() -> Vec<u8> {
    bundle(
        r#"{"key":"first","jdm":"{\"nodes\":[],\"edges\":[]}"},{"key":"second","jdm":"{\"edges\":[],\"nodes\":[]}"}"#,
        TWO_RULES,
    )
}

fn no_rules() -> Vec<u8> {
    bundle("", NO_RULES)
}

/// A store whose stored value and watch the test controls. A new watch
/// delivers nothing by itself, so only a fetch can show a value that
/// changed while no watch was open.
#[derive(Default)]
struct Store {
    stored: Option<Vec<u8>>,
    refuse_connections: usize,
    end_watches_at_once: bool,
    connects: Vec<Instant>,
    fetched_keys: Vec<String>,
    watch: Option<mpsc::UnboundedSender<Vec<u8>>>,
}

#[derive(Clone, Default)]
struct Fake(Arc<Mutex<Store>>);

impl Fake {
    fn store(&self) -> std::sync::MutexGuard<'_, Store> {
        self.0.lock().unwrap()
    }

    /// Delivers a value on the open watch.
    fn update(&self, value: Vec<u8>) {
        let store = self.store();
        store.watch.as_ref().unwrap().send(value).unwrap();
    }
}

struct FakeSession {
    store: Fake,
    updates: Option<mpsc::UnboundedReceiver<Vec<u8>>>,
}

impl Connector for Fake {
    type Session = FakeSession;

    fn name(&self) -> String {
        "the test store".to_owned()
    }

    async fn connect(&self) -> Result<FakeSession, String> {
        let mut store = self.store();
        store.connects.push(Instant::now());
        if store.refuse_connections > 0 {
            store.refuse_connections -= 1;
            return Err("connection refused".to_owned());
        }
        Ok(FakeSession {
            store: self.clone(),
            updates: None,
        })
    }
}

impl Session for FakeSession {
    async fn get(&mut self, key: &str) -> Result<Option<Vec<u8>>, String> {
        let mut store = self.store.store();
        store.fetched_keys.push(key.to_owned());
        Ok(store.stored.clone())
    }

    async fn watch(&mut self, _key: &str) -> Result<(), String> {
        let (sender, receiver) = mpsc::unbounded_channel();
        let mut store = self.store.store();
        store.watch = (!store.end_watches_at_once).then_some(sender);
        self.updates = Some(receiver);
        Ok(())
    }

    async fn next(&mut self) -> Result<Option<Vec<u8>>, String> {
        Ok(self.updates.as_mut().unwrap().recv().await)
    }
}

fn start(store: &Fake) -> Arc<ActiveRules> {
    let rules = Arc::new(ActiveRules::new("events", "logs.syslog"));
    tokio::spawn(follow(store.clone(), rules.clone()));
    rules
}

/// Waits, on the paused clock, until the status satisfies `wanted`.
async fn status(rules: &ActiveRules, wanted: impl Fn(&RulesStatus) -> bool) -> RulesStatus {
    let reached = async {
        loop {
            let status = rules.status();
            if wanted(&status) {
                return status;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    match tokio::time::timeout(Duration::from_secs(600), reached).await {
        Ok(status) => status,
        Err(_) => panic!("status stayed {:?}", rules.status()),
    }
}

fn current(digest: &str) -> RulesStatus {
    RulesStatus::Current {
        digest: digest.to_owned(),
    }
}

async fn watching(store: &Fake) {
    while store.store().watch.is_none() {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

#[tokio::test(start_paused = true)]
async fn a_starting_collector_activates_the_published_bundle() {
    let store = Fake::default();
    store.store().stored = Some(two_rules());

    let rules = start(&store);

    status(&rules, |status| *status == current(TWO_RULES)).await;
    assert_eq!(store.store().fetched_keys, [KEY]);
}

#[tokio::test(start_paused = true)]
async fn a_collector_with_nothing_published_waits_for_the_first_bundle() {
    let store = Fake::default();
    let rules = start(&store);

    let missing = status(&rules, |status| {
        matches!(status, RulesStatus::Missing { problem: Some(_) })
    })
    .await;
    assert_eq!(
        missing,
        RulesStatus::Missing {
            problem: Some(format!("no rule bundle is published at {KEY}"))
        }
    );
    assert!(rules.current().is_none());

    watching(&store).await;
    store.update(no_rules());
    status(&rules, |status| *status == current(NO_RULES)).await;
}

#[tokio::test(start_paused = true)]
async fn a_watched_update_replaces_the_ruleset_and_a_bad_one_does_not() {
    let store = Fake::default();
    store.store().stored = Some(no_rules());
    let rules = start(&store);
    status(&rules, |status| *status == current(NO_RULES)).await;
    watching(&store).await;

    store.update(two_rules());
    status(&rules, |status| *status == current(TWO_RULES)).await;

    // Declares the two-rule digest over different content.
    store.update(bundle("", TWO_RULES));
    let stale = status(&rules, |status| matches!(status, RulesStatus::Stale { .. })).await;
    assert!(matches!(stale, RulesStatus::Stale { digest, .. } if digest == TWO_RULES));
    assert_eq!(rules.current().unwrap().digest, TWO_RULES);
}

#[tokio::test(start_paused = true)]
async fn a_deleted_key_keeps_the_last_ruleset_and_reports_it_stale() {
    let store = Fake::default();
    store.store().stored = Some(two_rules());
    let rules = start(&store);
    status(&rules, |status| *status == current(TWO_RULES)).await;
    watching(&store).await;

    store.update(Vec::new());

    let stale = status(&rules, |status| matches!(status, RulesStatus::Stale { .. })).await;
    assert_eq!(
        stale,
        RulesStatus::Stale {
            digest: TWO_RULES.to_owned(),
            problem: format!("no rule bundle is published at {KEY}"),
        }
    );
    assert_eq!(rules.current().unwrap().digest, TWO_RULES);
}

#[tokio::test(start_paused = true)]
async fn a_bundle_published_while_the_watch_was_down_is_fetched_on_reconnect() {
    let store = Fake::default();
    store.store().stored = Some(two_rules());
    let rules = start(&store);
    status(&rules, |status| *status == current(TWO_RULES)).await;
    watching(&store).await;

    // The watch ends, and the bundle changes before another one opens.
    {
        let mut store = store.store();
        store.stored = Some(no_rules());
        store.watch = None;
    }

    status(&rules, |status| *status == current(NO_RULES)).await;
    assert_eq!(store.store().connects.len(), 2);
}

#[tokio::test(start_paused = true)]
async fn a_store_whose_watch_keeps_ending_is_not_retried_every_second() {
    let store = Fake::default();
    {
        let mut store = store.store();
        store.stored = Some(two_rules());
        store.end_watches_at_once = true;
    }
    let rules = start(&store);

    while store.store().connects.len() < 8 {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let connects = store.store().connects.clone();
    let waits: Vec<u64> = connects
        .windows(2)
        .map(|pair| (pair[1] - pair[0]).as_secs())
        .collect();
    assert_eq!(waits, [1, 2, 4, 8, 16, 30, 30]);
    assert_eq!(rules.current().unwrap().digest, TWO_RULES);
}

#[tokio::test(start_paused = true)]
async fn a_connection_that_lasted_resets_the_retry_interval() {
    let store = Fake::default();
    {
        let mut store = store.store();
        store.stored = Some(two_rules());
        // Five refusals grow the next wait to the 30 second ceiling.
        store.refuse_connections = 5;
    }
    let rules = start(&store);
    status(&rules, |status| *status == current(TWO_RULES)).await;
    watching(&store).await;

    // The watch stays healthy for a minute, then ends.
    tokio::time::sleep(Duration::from_secs(60)).await;
    let ended = Instant::now();
    store.store().watch = None;

    while store.store().connects.len() < 7 {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let reconnected = store.store().connects[6];
    assert_eq!((reconnected - ended).as_secs(), 1);
    assert_eq!(rules.current().unwrap().digest, TWO_RULES);
}

#[tokio::test(start_paused = true)]
async fn an_unreachable_store_is_retried_at_a_bounded_growing_interval() {
    let store = Fake::default();
    {
        let mut store = store.store();
        store.stored = Some(two_rules());
        store.refuse_connections = 7;
    }
    let rules = start(&store);

    let missing = status(&rules, |status| {
        matches!(status, RulesStatus::Missing { problem: Some(_) })
    })
    .await;
    assert_eq!(
        missing,
        RulesStatus::Missing {
            problem: Some("could not connect to the test store: connection refused".to_owned())
        }
    );

    status(&rules, |status| *status == current(TWO_RULES)).await;
    let connects = store.store().connects.clone();
    let waits: Vec<u64> = connects
        .windows(2)
        .map(|pair| (pair[1] - pair[0]).as_secs())
        .collect();
    assert_eq!(waits, [1, 2, 4, 8, 16, 30, 30]);
}

/// [`NatsBucket`] against a real nats-server: the binary Bazel stages in
/// `NATS_SERVER_BIN`, or `nats-server` on `PATH` under Cargo.
mod nats;
