use super::*;
use serde_json::json;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixListener,
};

fn example(id: &str, state: &str) -> serde_json::Value {
    json!({"Id":id,"Name":"/example","Config":{"Labels":{
        "com.docker.compose.project":"example","com.docker.compose.service":"worker",
        "com.docker.compose.oneoff":"True","example.private":"omit"}},
        "State":{"Status":state,"ExitCode":0,"Health":{"Status":"unhealthy","Log":["omit"]}},
        "RestartCount":3})
}

#[test]
fn missing_or_unrecognized_health_and_invalid_label_values_stay_unknown() {
    for value in [json!(null), json!({"Status":"omit"})] {
        let mut row = example(&"b".repeat(64), "running");
        row["State"]["Health"] = value;
        row["Config"]["Labels"]["com.docker.compose.project"] = json!("/omit");
        let projection = serde_json::from_value::<ContainerStatus>(row)
            .unwrap()
            .into_lookup()
            .unwrap();
        assert_eq!(projection.identity.annotations["docker.health"], "unknown");
        assert!(projection.identity.labels.is_empty());
        assert!(!serde_json::to_string(&projection).unwrap().contains("omit"));
    }
}

async fn run(script: Vec<(String, u16, serde_json::Value)>, limit: usize) -> Result<Collection> {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("test.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = async move {
        for (path, status, payload) in script {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = String::new();
            stream.read_to_string(&mut request).await.unwrap();
            assert_eq!(
                request.lines().next().unwrap(),
                format!("GET {path} HTTP/1.1")
            );
            let body = payload.to_string();
            stream
                .write_all(
                    format!(
                        "HTTP/1.1 {status} Test\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    )
                    .as_bytes(),
                )
                .await
                .unwrap();
        }
    };
    let (result, ()) = tokio::time::timeout(Duration::from_secs(3), async {
        tokio::join!(collect(&socket, limit), server)
    })
    .await
    .expect("script did not complete");
    result
}

#[tokio::test]
async fn lists_all_including_exited_jobs_and_reports_truncation() {
    let first = "a".repeat(64);
    let second = "b".repeat(64);
    let output = run(
        vec![
            (
                "/containers/json?all=true".into(),
                200,
                json!([{"Id":first},{"Id":second},{"Id":"c".repeat(64)}]),
            ),
            (
                format!("/containers/{first}/json"),
                200,
                example(&first, "running"),
            ),
            (
                format!("/containers/{second}/json"),
                200,
                example(&second, "exited"),
            ),
        ],
        2,
    )
    .await
    .unwrap();
    assert_eq!(output.degradation, Some("identity_limit_truncated"));
    assert_eq!(output.identities.len(), 2);
    let active = &output.identities[0].identity;
    assert_eq!(active.annotations["docker.health"], "unhealthy");
    assert!(!active.annotations.contains_key("docker.exit_code"));
    let exited = &output.identities[1].identity;
    assert_eq!(exited.annotations["docker.health"], "unknown");
    assert_eq!(exited.annotations["docker.exit_code"], "0");
    assert_eq!(exited.labels["com.docker.compose.oneoff"], "true");
    assert!(
        !serde_json::to_string(&output.identities)
            .unwrap()
            .contains("omit")
    );
}

#[tokio::test]
async fn omitted_detail_is_partial_and_denied_list_is_never_empty_success() {
    let first = "a".repeat(64);
    let second = "b".repeat(64);
    let path = "/containers/json?all=true";
    let output = run(
        vec![
            (path.into(), 200, json!([{"Id":first},{"Id":second}])),
            (
                format!("/containers/{first}/json"),
                404,
                json!({"message":"omit"}),
            ),
            (
                format!("/containers/{second}/json"),
                200,
                example(&second, "paused"),
            ),
        ],
        2,
    )
    .await
    .unwrap();
    assert_eq!(output.degradation, Some("docker_status_incomplete"));
    assert_eq!(output.identities.len(), 1);
    assert_eq!(output.identities[0].container_id, second);
    let denied = run(vec![(path.into(), 403, json!({"message":"omit"}))], 3).await;
    assert!(denied.is_err());
    assert!(!denied.err().unwrap().to_string().contains("omit"));
    let empty = run(vec![(path.into(), 200, json!([]))], 3).await.unwrap();
    assert!(empty.identities.is_empty());
    assert!(empty.degradation.is_none());
}
