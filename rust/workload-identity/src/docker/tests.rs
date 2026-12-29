use super::*;
use serde_json::json;
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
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

async fn request_headers(stream: &mut UnixStream) -> String {
    let mut reader = BufReader::new(stream);
    let mut headers = String::new();
    while !headers.ends_with("\r\n\r\n") {
        assert_ne!(reader.read_line(&mut headers).await.unwrap(), 0);
    }
    headers
}

#[tokio::test]
async fn one_shot_stats_keeps_the_request_open_until_docker_replies() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let path = format!(
        "/containers/{}/stats?stream=false&one-shot=true",
        "f".repeat(64)
    );
    let server = async {
        let (mut stream, _) = listener.accept().await.unwrap();
        let headers = request_headers(&mut stream).await;
        assert!(
            headers
                .lines()
                .any(|h| h.eq_ignore_ascii_case("Connection: close"))
        );
        // Docker can send 200 and cancel a pending stats read on client EOF.
        let mut probe = [0];
        let body =
            match tokio::time::timeout(Duration::from_millis(20), stream.read(&mut probe)).await {
                Ok(Ok(0)) => "",
                Err(_) => r#"{"pids_stats":{"current":7}}"#,
                other => panic!("unexpected read after GET headers: {other:?}"),
            };
        let reply = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(reply.as_bytes()).await.unwrap();
    };
    let (reply, ()) = tokio::time::timeout(Duration::from_secs(2), async {
        tokio::join!(
            docker_read::<serde_json::Value>(&socket, &path, 1024),
            server
        )
    })
    .await
    .unwrap();
    assert_eq!(reply.unwrap()["pids_stats"]["current"], 7);
}

async fn run(script: Vec<(String, u16, serde_json::Value)>, limit: usize) -> Result<Collection> {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("test.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = async move {
        for (path, status, payload) in script {
            let (mut stream, _) = listener.accept().await.unwrap();
            let request = request_headers(&mut stream).await;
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

fn rfc3339_offset(seconds: i64) -> String {
    (chrono::Utc::now() + chrono::Duration::seconds(seconds))
        .to_rfc3339_opts(chrono::SecondsFormat::Nanos, true)
}

fn poll_containers(
    socket: &std::path::Path,
    count: usize,
) -> tokio::task::JoinHandle<(serde_json::Value, Option<String>)> {
    let mut poll = stats::Poll::new(socket);
    let mut identities = Vec::new();
    for n in 1..=count {
        let row =
            serde_json::from_value::<ContainerStatus>(example(&format!("{n:064x}"), "running"))
                .unwrap()
                .into_lookup()
                .unwrap();
        poll.track(&row, Some("1970-01-01T00:00:01Z"));
        identities.push(row);
    }
    tokio::spawn(async move {
        let report = poll.collect(&identities).await;
        assert!(report.observed_at_unix_nano > 0);
        let workloads = serde_json::to_value(report.workloads).unwrap();
        for row in workloads.as_array().unwrap() {
            let observed = row["observed_at_unix_nano"].as_u64().unwrap();
            assert!(observed <= report.observed_at_unix_nano);
            assert!(report.observed_at_unix_nano - observed <= 5 * 60 * 1_000_000_000);
        }
        (workloads, report.diagnostic)
    })
}

async fn accept_stats(listener: &UnixListener, count: usize) -> Vec<(String, UnixStream)> {
    tokio::time::timeout(Duration::from_secs(1), async {
        let mut active = Vec::new();
        for _ in 0..count {
            let (mut stream, _) = listener.accept().await.unwrap();
            let headers = request_headers(&mut stream).await;
            let id = headers.split('/').nth(2).unwrap().to_owned();
            assert_eq!(
                headers.lines().next().unwrap(),
                format!("GET /containers/{id}/stats?stream=false&one-shot=true HTTP/1.1")
            );
            active.push((id, stream));
        }
        active
    })
    .await
    .expect("stats requests must overlap before any replies arrive")
}

async fn send_reply(mut stream: UnixStream, status: u16, body: serde_json::Value) {
    let body = body.to_string();
    let reply = format!(
        "HTTP/1.1 {status} Test\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(reply.as_bytes()).await.unwrap();
}

async fn stats_then_inspect_at(
    listener: &UnixListener,
    request: (String, UnixStream),
    read: &str,
) -> UnixStream {
    let (id, stream) = request;
    send_reply(
        stream,
        200,
        json!({
            "id":id, "read":read, "pids_stats":{"current":7}
        }),
    )
    .await;
    tokio::time::timeout(Duration::from_secs(1), async {
        let (mut check, _) = listener.accept().await.unwrap();
        let headers = request_headers(&mut check).await;
        assert_eq!(
            headers.lines().next().unwrap(),
            format!("GET /containers/{id}/json HTTP/1.1")
        );
        check
    })
    .await
    .expect("after stats, verify the same container")
}

async fn stats_then_inspect(listener: &UnixListener, request: (String, UnixStream)) -> UnixStream {
    stats_then_inspect_at(listener, request, &rfc3339_offset(-5)).await
}

async fn respond_stats_at(listener: &UnixListener, request: (String, UnixStream), read: &str) {
    let mut row = example(&request.0, "running");
    row["State"]["StartedAt"] = json!("1970-01-01T00:00:01Z");
    send_reply(stats_then_inspect_at(listener, request, read).await, 200, row).await;
}

async fn respond_stats(listener: &UnixListener, request: (String, UnixStream)) {
    respond_stats_at(listener, request, &rfc3339_offset(-5)).await;
}

#[tokio::test]
async fn stats_reads_overlap_within_a_fixed_bound_and_publish_in_inventory_order() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 5);
    let mut active = accept_stats(&listener, 4).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(20), listener.accept())
            .await
            .is_err(),
        "the collector admitted more than four concurrent reads"
    );
    // Release a slot out of order. The fifth request should immediately fill it.
    active.sort_by(|a, b| a.0.cmp(&b.0));
    respond_stats(&listener, active.pop().unwrap()).await;
    respond_stats(&listener, accept_stats(&listener, 1).await.pop().unwrap()).await;
    for request in active.into_iter().rev() {
        respond_stats(&listener, request).await;
    }
    let (published, diagnostic) = client.await.unwrap();
    assert!(diagnostic.is_none());
    let ids: Vec<_> = published
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["container_id"].as_str().unwrap())
        .collect();
    assert_eq!(
        ids,
        (1..=5).map(|i| format!("{i:064x}")).collect::<Vec<_>>()
    );
}

#[tokio::test]
async fn stalled_stats_reads_close_at_request_and_pass_deadlines() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 20);

    // Advance only with requests outstanding. The first group should close
    // after three seconds. The last group has less time left in the pass.
    for millis in [3_100, 5_600, 1_400] {
        let active = accept_stats(&listener, 4).await;
        tokio::time::pause();
        tokio::time::advance(Duration::from_millis(millis)).await;
        tokio::time::resume();
        tokio::time::timeout(Duration::from_millis(400), async {
            for (_, mut stream) in active {
                assert_eq!(stream.read(&mut [0u8; 1]).await.unwrap(), 0);
            }
        })
        .await
        .expect("expired stats sockets must close");
    }
    let (results, diagnostic) = tokio::time::timeout(Duration::from_millis(300), client)
        .await
        .expect("the pass must end after ten seconds")
        .unwrap();
    assert_eq!(results, json!([]));
    assert_eq!(
        diagnostic.as_deref(),
        Some(
            "Docker metrics collected for 0 of 20 running containers \
              (timeouts=12, request_or_decode_errors=0, invalid_or_empty=0, unverified_instance=0, skipped=8)"
        )
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(20), listener.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn a_stats_read_in_the_third_second_is_usable() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 1);
    let request = accept_stats(&listener, 1).await.pop().unwrap();
    tokio::time::pause();
    tokio::time::advance(Duration::from_millis(2_400)).await;
    tokio::time::resume();
    // Give the request timer an opportunity to fire before sending the response.
    tokio::time::sleep(Duration::from_millis(10)).await;
    respond_stats(&listener, request).await;
    let (results, diagnostic) = client.await.unwrap();
    assert!(diagnostic.is_none());
    assert_eq!(results[0]["gauges"]["pids.current"], 7);
}

#[tokio::test]
async fn partial_stats_diagnostic_counts_failure_classes_without_response_details() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 6);
    for (status, body) in [
        ("403 omit", "private"),
        ("200 OK", "bad json"),
        (
            "200 OK",
            r#"{"read":"1970-01-01T00:00:02Z","unknown":"omit"}"#,
        ),
        (
            "200 OK",
            r#"{"read":"bad time","pids_stats":{"current":7}}"#,
        ),
        ("200 OK", "{}"),
    ] {
        let (_, mut stream) = accept_stats(&listener, 1).await.pop().unwrap();
        let reply = format!(
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(reply.as_bytes()).await.unwrap();
    }
    respond_stats(&listener, accept_stats(&listener, 1).await.pop().unwrap()).await;
    let (results, diagnostic) = client.await.unwrap();
    assert_eq!(results.as_array().unwrap().len(), 1);
    assert_eq!(
        diagnostic.as_deref(),
        Some(
            "Docker metrics collected for 1 of 6 running containers \
              (timeouts=0, request_or_decode_errors=2, invalid_or_empty=3, unverified_instance=0, skipped=0)"
        )
    );
}

#[tokio::test]
async fn stats_must_belong_to_the_same_running_instance() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 4);
    let requests = accept_stats(&listener, 4).await;
    for (i, request) in requests.into_iter().enumerate() {
        let mut row = example(&request.0, "running");
        row["State"]["StartedAt"] = json!("1970-01-01T00:00:01Z");
        match i {
            0 => row["State"]["Status"] = json!("exited"),
            1 => row["Id"] = json!("e".repeat(64)),
            2 => row["State"]["StartedAt"] = json!(null),
            _ => {}
        }
        let inspect = stats_then_inspect(&listener, request).await;
        send_reply(inspect, if i == 3 { 404 } else { 200 }, row).await;
    }
    let (results, diagnostic) = client.await.unwrap();
    assert_eq!(results, json!([]));
    assert_eq!(
        diagnostic.as_deref(),
        Some(
            "Docker metrics collected for 0 of 4 running containers \
              (timeouts=0, request_or_decode_errors=1, invalid_or_empty=0, unverified_instance=3, skipped=0)"
        )
    );
}

#[tokio::test]
async fn reinspection_uses_the_original_slot_and_remaining_timeout() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 5);
    let mut active = accept_stats(&listener, 4).await;
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(2)).await;
    tokio::time::resume();
    let mut inspect = stats_then_inspect(&listener, active.pop().unwrap()).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(20), listener.accept())
            .await
            .is_err(),
        "a re-inspection must still occupy one slot"
    );
    tokio::time::pause();
    tokio::time::advance(Duration::from_millis(1_100)).await;
    tokio::time::resume();
    let closed = tokio::time::timeout(Duration::from_millis(300), inspect.read(&mut [0u8; 1]))
        .await
        .expect("re-inspection cannot restart the three-second timeout")
        .unwrap();
    assert_eq!(closed, 0);
    respond_stats(&listener, accept_stats(&listener, 1).await.pop().unwrap()).await;
    let (results, diagnostic) = client.await.unwrap();
    assert_eq!(results.as_array().unwrap().len(), 1);
    assert_eq!(results[0]["container_id"], format!("{:064x}", 5));
    assert!(diagnostic.unwrap().contains("timeouts=4,"));
}

#[tokio::test]
async fn out_of_window_readings_are_excluded_individually_and_reported() {
    let tmp = tempfile::tempdir().unwrap();
    let socket = tmp.path().join("stats.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = poll_containers(&socket, 3);
    let mut requests = accept_stats(&listener, 3).await;
    requests.sort_by(|a, b| a.0.cmp(&b.0));
    let [future, stale, valid] = requests.try_into().unwrap();
    respond_stats_at(&listener, future, &rfc3339_offset(60)).await;
    respond_stats_at(&listener, stale, &rfc3339_offset(-360)).await;
    respond_stats_at(&listener, valid, &rfc3339_offset(-5)).await;
    let (results, diagnostic) = client.await.unwrap();
    let rows = results.as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["container_id"], format!("{:064x}", 3));
    assert_eq!(
        diagnostic.as_deref(),
        Some(
            "Docker metrics collected for 1 of 3 running containers \
              (timeouts=0, request_or_decode_errors=0, invalid_or_empty=2, unverified_instance=0, skipped=0)"
        )
    );
}
