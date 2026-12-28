//! Exercise the scoped collector and leaf grants from ManagedComponentNatsPermissions.
//! The local domain has no rule bucket. Both the read and the push consumer
//! must go to the hub, even while telemetry stays local.
use super::*;

const RULE_API: &str = r#"
    "$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules",
    "$JS.hub.API.DIRECT.GET.KV_serviceradar-zen-rules.>",
    "$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules",
    "$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules.>",
    "$JS.hub.API.CONSUMER.DELETE.KV_serviceradar-zen-rules.>"
"#;

fn start_hub(dir: &Path, port: u16, leaf: u16) -> Broker {
    let path = dir.join("hub.conf");
    let config = format!(
        r#"
        listen: 127.0.0.1:{port}
        jetstream {{ store_dir: {:?}, domain: hub }}
        leafnodes {{ listen: 127.0.0.1:{leaf} }}
        no_auth_user: owner
        link = {{
            allow: [
                "$JS.edge_example.API.>", "$JS.S.>", "$JSC.R.>", "$JS.FC.>",
                "$JS.ACK.>", "_INBOX.>", "serviceradar.control.>", {RULE_API}
            ]
            deny: ["logs.>", "otel.>", "flows.raw.>", "traps.snmp.>", "arancini.>", "events.>", "metrics.>"]
        }}
        authorization {{
            users: [
                {{user: owner}},
                {{user: leaf, password: synthetic-loopback, permissions: {{publish: $link, subscribe: $link}} }}
            ]
        }}
    "#,
        dir.join("hub")
    );
    std::fs::write(&path, config).unwrap();
    Broker::spawn(path, port)
}

fn start_edge(dir: &Path, port: u16, leaf: u16) -> Broker {
    let path = dir.join("edge.conf");
    let config = format!(
        r#"
        listen: 127.0.0.1:{port}
        jetstream {{ store_dir: {:?}, domain: edge_example }}
        leafnodes {{ remotes: [{{url: "nats-leaf://leaf:synthetic-loopback@127.0.0.1:{leaf}"}}] }}
        no_auth_user: collector
        authorization {{
            users: [{{
                user: collector
                permissions: {{
                    publish: [
                        "logs.normalized.syslog", "$JS.ACK.>", "_INBOX.>",
                        "$JS.FC.KV_serviceradar-zen-rules.>", {RULE_API}
                    ]
                    subscribe: ["_INBOX.>"]
                }}
            }}]
        }}
    "#,
        dir.join("edge")
    );
    std::fs::write(&path, config).unwrap();
    Broker::spawn(path, port)
}

#[tokio::test]
async fn scoped_collector_reads_and_watches_the_hub_bucket_from_a_leaf() {
    let dir = tempfile::tempdir().unwrap();
    let reserved = [(); 3].map(|_| TcpListener::bind("127.0.0.1:0").unwrap());
    let [hub_port, leaf, edge_port] = reserved.each_ref().map(|s| s.local_addr().unwrap().port());
    drop(reserved);
    let mut hub = start_hub(dir.path(), hub_port, leaf);
    let bucket = hub.bucket("hub").await;
    bucket.put(KEY, two_rules().into()).await.unwrap();

    let edge = start_edge(dir.path(), edge_port, leaf);
    let rules = follow_bucket(edge.url(), "hub");
    settled(&rules, |status| *status == current(TWO_RULES)).await;
    bucket.put(KEY, no_rules().into()).await.unwrap();
    settled(&rules, |status| *status == current(NO_RULES)).await;

    // The collector stays connected to the edge broker during a hub outage.
    hub.stop();
    let stale = settled(&rules, |s| matches!(s, RulesStatus::Stale { .. })).await;
    assert!(matches!(stale, RulesStatus::Stale { digest, .. } if digest == NO_RULES));

    let starting = follow_bucket(edge.url(), "hub");
    settled(&starting, |s| {
        matches!(s, RulesStatus::Missing { problem: Some(_) })
    })
    .await;
    hub.restart();
    let bucket = hub.bucket("hub").await;
    bucket.put(KEY, two_rules().into()).await.unwrap();
    for reader in [&rules, &starting] {
        settled(reader, |status| *status == current(TWO_RULES)).await;
    }
    bucket.put(KEY, no_rules().into()).await.unwrap();
    for reader in [&rules, &starting] {
        settled(reader, |status| *status == current(NO_RULES)).await;
    }
}
