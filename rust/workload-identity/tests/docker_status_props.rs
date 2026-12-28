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
