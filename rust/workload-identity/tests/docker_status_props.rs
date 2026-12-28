//! Generated Docker data must never expand the set of fields retained by the agent.
use hegel::{TestCase, generators as gs};
use serde_json::json;
use serviceradar_workload_identity::docker::status::ContainerStatus;

#[hegel::test]
fn allowlisted_status_is_independent_of_other_fields(tc: TestCase) {
    let arbitrary = tc.draw(gs::binary().max_size(1024));
    let exit = tc.draw(gs::integers::<i32>());
    let restarts = tc.draw(gs::integers::<u32>());
    let state = [
        "running",
        "exited",
        "restarting",
        "paused",
        "dead",
        "created",
        "removing",
        "not_known",
    ][usize::from(tc.draw(gs::integers::<u8>())) % 8];
    let mut spec = json!({
        "Id":"c".repeat(64),"Name":"/example-service","RestartCount":restarts,
        "State":{"Status":state,"ExitCode":exit,"Health":{"Status":"healthy"}},
        "Config":{"Labels":{"com.docker.compose.project":"example","com.docker.compose.service":"worker"}}
    });
    let project = |s| {
        serde_json::from_value::<ContainerStatus>(s)
            .unwrap()
            .into_lookup()
            .unwrap()
    };
    let before = project(spec.clone());
    spec["Config"]["Env"] = json!([arbitrary]);
    spec["Config"]["Labels"]["extra"] = json!(arbitrary);
    spec["State"]["Health"]["Log"] = json!([arbitrary]);
    spec["Path"] = json!(arbitrary);
    spec["Args"] = json!([arbitrary]);
    let actual = project(spec);
    assert_eq!(actual, before);
    let attrs = actual.identity.annotations;
    assert_eq!(attrs["docker.restart_count"], restarts.to_string());
    assert_eq!(
        attrs["docker.state"],
        if state == "not_known" {
            "unknown"
        } else {
            state
        }
    );
    assert_eq!(
        attrs["docker.health"],
        if state == "running" {
            "healthy"
        } else {
            "unknown"
        }
    );
    assert_eq!(
        attrs.get("docker.exit_code"),
        matches!(state, "exited" | "dead")
            .then(|| exit.to_string())
            .as_ref()
    );
    assert_eq!(actual.identity.labels.len(), 2);
}

#[hegel::test]
fn docker_metrics_sum_only_matching_operations_without_losing_precision(tc: TestCase) {
    use serviceradar_workload_identity::docker::stats::ContainerStats;
    let a = tc.draw(gs::integers::<u64>());
    let b = tc.draw(gs::integers::<u64>());
    let memory = tc.draw(gs::integers::<u64>());
    let nanos = tc.draw(gs::integers::<u64>());
    let body = json!({
        "read": "1970-01-01T00:00:02Z",
        "cpu_stats": {"cpu_usage":{"total_usage":nanos},"system_cpu_usage":a},
        "memory_stats":{"usage":memory,"limit":b},
        "blkio_stats": {
            "io_service_bytes_recursive": [
                {"op":"Read","value":a}, {"op":"read","value":b},
                {"op":"Write","value":b}, {"op":"Total","value":a},
                {"op":"Sync","value":b}
            ],
            "io_serviced_recursive":null
        }
    });
    let sample = serde_json::from_value::<ContainerStats>(body).unwrap();
    let output = serde_json::to_value(sample.readings(&"a".repeat(64), 1).unwrap()).unwrap();
    let mut expected = json!({"cpu.usage_usec":nanos/1000,"io.wbytes":b});
    let bytes = u128::from(a) + u128::from(b);
    if let Ok(total) = u64::try_from(bytes) {
        expected["io.rbytes"] = json!(total);
    }
    assert_eq!(output["counters"], expected);
    assert_eq!(output["gauges"], json!({"memory.current":memory}));
}

#[test]
fn a_different_container_or_an_empty_stopped_response_cannot_publish_zeros() {
    use serviceradar_workload_identity::docker::stats::ContainerStats;
    let expected = "a".repeat(64);
    for (id, read) in [
        ("b".repeat(64), "1970-01-01T00:00:02Z"),
        (expected.clone(), "0001-01-01T00:00:00Z"),
        (expected.clone(), "1970-01-01T00:00:00.999Z"),
    ] {
        let sample = serde_json::from_value::<ContainerStats>(json!({
            "id": id, "read":read, "cpu_stats":{"cpu_usage":{"total_usage":0}}
        }))
        .unwrap();
        assert!(sample.readings(&expected, 1_000_000_000).is_none());
    }
}
