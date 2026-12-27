mod fake_server;
mod hardening;

use std::io::Read;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use flate2::read::GzDecoder;
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
use tokio::sync::Mutex;

use self::fake_server::{read_http_request, read_remaining_body, write_json_response};
use crate::{
    AdaptiveAdmission, AdmissionConfig, AdmissionError, LoadBodyBuilder, LoadError, LoadErrorClass,
    LoadFormat, LoadOptions, LoadOutcome, StreamLoadClient, StreamLoadConfig,
    classify_admission_error, classify_http_status, classify_load_status,
};

#[test]
fn deterministic_label_and_buffer_reuse() {
    let mut builder = LoadBodyBuilder::new("logs", "otel_logs", LoadFormat::NdJson, 128);
    builder.push_row(br#"{"msg":"alpha"}"#);
    builder.push_row(br#"{"msg":"beta"}"#);
    let first = builder.finish().unwrap();
    assert_eq!(first.row_count, 2);
    assert!(builder.is_empty());
    assert_eq!(builder.row_count(), 0);
    assert!(first.label.starts_with("sr-"));
    assert_eq!(first.label.len(), 35);

    builder.push_row(br#"{"msg":"alpha"}"#);
    builder.push_row(br#"{"msg":"beta"}"#);
    let second = builder.finish().unwrap();
    assert_eq!(first.label, second.label);
    assert_eq!(first.bytes, second.bytes);

    builder.push_row(br#"{"msg":"gamma"}"#);
    let third = builder.finish().unwrap();
    assert_ne!(first.label, third.label);

    let mut csv_builder = LoadBodyBuilder::new(
        "metrics",
        "cpu_metrics",
        LoadFormat::Csv {
            column_separator: ",".to_owned(),
            row_delimiter: "\n".to_owned(),
        },
        64,
    )
    .with_gzip(true);
    csv_builder.push_row(b"host1,0.5");
    csv_builder.push_row(b"host2,0.8");
    let gz_body = csv_builder.finish().unwrap();
    assert!(gz_body.gzip);
    assert_eq!(gz_body.compression_header(), Some("gzip"));
    let mut decoded = String::new();
    GzDecoder::new(&gz_body.bytes[..])
        .read_to_string(&mut decoded)
        .unwrap();
    assert_eq!(decoded, "host1,0.5\nhost2,0.8\n");
}

#[test]
fn error_classification_matches_stream_load() {
    assert_eq!(
        classify_load_status("Fail", "too many versions for tablet 1001"),
        LoadErrorClass::Overload
    );
    assert_eq!(
        classify_load_status("FAIL", "current running txns on db 1002 is 100"),
        LoadErrorClass::Overload
    );
    assert_eq!(
        classify_load_status("Fail", "exceed http cuncurrent limit"),
        LoadErrorClass::Overload
    );
    assert_eq!(
        classify_load_status("Fail", "memory of load exceed limit"),
        LoadErrorClass::Overload
    );
    assert_eq!(classify_http_status(429), LoadErrorClass::Overload);
    assert_eq!(classify_http_status(503), LoadErrorClass::Overload);
    assert_eq!(
        classify_admission_error(AdmissionError::Full),
        LoadErrorClass::Overload
    );

    assert_eq!(
        classify_load_status("Fail", "Couldn't open transport for be:8060"),
        LoadErrorClass::Transient
    );
    assert_eq!(
        classify_load_status("Publish Timeout", "txn timed out"),
        LoadErrorClass::Transient
    );
    assert_eq!(
        classify_load_status("PREPARE", ""),
        LoadErrorClass::Transient
    );
    for status in [400, 401, 403, 404, 413] {
        assert_eq!(classify_http_status(status), LoadErrorClass::Transient);
    }
    assert_eq!(classify_http_status(500), LoadErrorClass::Transient);
    assert_eq!(classify_http_status(502), LoadErrorClass::Transient);
    assert_eq!(classify_http_status(504), LoadErrorClass::Transient);

    assert_eq!(
        classify_load_status("Fail", "parse error: value out of range for column ts"),
        LoadErrorClass::DataError
    );
    assert_eq!(
        classify_load_status("Fail", "failed to prepare column schema"),
        LoadErrorClass::Transient
    );
    assert!(!LoadErrorClass::DataError.is_retryable());
    assert!(LoadErrorClass::Overload.is_retryable());
    assert!(LoadErrorClass::Transient.is_retryable());
}

#[test]
fn adaptive_admission_aimd_behavior() {
    let mut adm = AdaptiveAdmission::new(AdmissionConfig {
        min_concurrency: 1,
        max_concurrency: 6,
        initial_concurrency: 4,
        success_streak_to_increase: 3,
    });

    assert_eq!(adm.current_limit(), 4);
    assert!(adm.try_acquire());
    adm.release_error(LoadErrorClass::Overload);
    assert_eq!(adm.current_limit(), 2);

    assert!(adm.try_acquire());
    adm.release_error(LoadErrorClass::Overload);
    assert_eq!(adm.current_limit(), 1);

    // Clamped at min_concurrency.
    assert!(adm.try_acquire());
    adm.release_error(LoadErrorClass::Overload);
    assert_eq!(adm.current_limit(), 1);

    // Successes without queue pressure do not grow concurrency.
    for _ in 0..5 {
        assert!(adm.try_acquire());
        adm.release_success(false);
    }
    assert_eq!(adm.current_limit(), 1);

    // Streak under queue pressure raises concurrency by +1.
    for _ in 0..3 {
        assert!(adm.try_acquire());
        adm.release_success(true);
    }
    assert_eq!(adm.current_limit(), 2);

    // Transient failure resets streak without halving.
    assert!(adm.try_acquire());
    adm.release_success(true);
    assert!(adm.try_acquire());
    adm.release_error(LoadErrorClass::Transient);
    assert_eq!(adm.current_limit(), 2);
    assert_eq!(adm.success_streak(), 0);
}

#[tokio::test]
async fn fe_to_be_307_redirect_sends_body_once_and_reuses_be_conn() {
    let fe_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let be_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let fe_addr = fe_listener.local_addr().unwrap();
    let be_addr = be_listener.local_addr().unwrap();

    let fe_body_bytes = Arc::new(AtomicUsize::new(0));
    let fe_body_bytes_srv = fe_body_bytes.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = fe_listener.accept().await {
            if let Some(req) = read_http_request(&mut stream).await {
                fe_body_bytes_srv.fetch_add(req.body.len(), Ordering::SeqCst);
                let loc = format!("http://{be_addr}{}", req.target);
                let resp = format!(
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: {loc}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                );
                let _ = stream.write_all(resp.as_bytes()).await;
                let _ = stream.flush().await;
            }
        }
    });

    let be_conns = Arc::new(AtomicUsize::new(0));
    let be_requests = Arc::new(Mutex::new(Vec::new()));
    let be_conns_srv = be_conns.clone();
    let be_requests_srv = be_requests.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = be_listener.accept().await {
            be_conns_srv.fetch_add(1, Ordering::SeqCst);
            while let Some(mut req) = read_http_request(&mut stream).await {
                if req.headers.contains_key("expect") {
                    let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                    let _ = stream.flush().await;
                    read_remaining_body(&mut stream, &mut req).await;
                }
                let label = req.headers.get("label").cloned().unwrap_or_default();
                be_requests_srv.lock().await.push(req);
                let body = format!(
                    r#"{{"TxnId":42,"Label":"{label}","Status":"Success","NumberLoadedRows":1,"NumberFilteredRows":0}}"#
                );
                write_json_response(&mut stream, "200 OK", &body).await;
            }
        }
    });

    let client = StreamLoadClient::new(StreamLoadConfig::new(
        format!("http://{fe_addr}"),
        "serviceradar",
        "writer",
        "secret",
    ))
    .unwrap();

    let mut builder = LoadBodyBuilder::new("logs", "otel_logs", LoadFormat::NdJson, 64);
    builder.push_row(br#"{"id":"1"}"#);
    let body1 = builder.finish().unwrap();
    let opts = LoadOptions::default();

    let out1 = client.load("otel_logs", &body1, &opts).await.unwrap();
    assert_eq!(
        out1,
        LoadOutcome::Committed {
            label: body1.label.clone(),
            loaded_rows: 1,
            txn_id: Some(42),
            reconciled: false,
        }
    );
    assert_eq!(fe_body_bytes.load(Ordering::SeqCst), 0);

    builder.push_row(br#"{"id":"2"}"#);
    let body2 = builder.finish().unwrap();
    let out2 = client.load("otel_logs", &body2, &opts).await.unwrap();
    assert!(matches!(out2, LoadOutcome::Committed { .. }));
    assert_eq!(fe_body_bytes.load(Ordering::SeqCst), 0);

    let reqs = be_requests.lock().await;
    assert_eq!(reqs.len(), 2);
    assert_eq!(reqs[0].body, body1.bytes);
    assert_eq!(reqs[1].body, body2.bytes);
    assert_eq!(
        be_conns.load(Ordering::SeqCst),
        1,
        "BE keep-alive socket should be reused"
    );
}

#[tokio::test]
async fn dropped_response_reconciles_visible_via_get_load_state() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    let put_count = Arc::new(AtomicUsize::new(0));
    let state_count = Arc::new(AtomicUsize::new(0));
    let put_count_srv = put_count.clone();
    let state_count_srv = state_count.clone();

    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            while let Some(mut req) = read_http_request(&mut stream).await {
                if req.method == "PUT" {
                    put_count_srv.fetch_add(1, Ordering::SeqCst);
                    let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                    let _ = stream.flush().await;
                    read_remaining_body(&mut stream, &mut req).await;
                    // Drop the TCP connection without answering the PUT.
                    break;
                } else if req
                    .target
                    .starts_with("/api/serviceradar/get_load_state?label=")
                {
                    state_count_srv.fetch_add(1, Ordering::SeqCst);
                    write_json_response(&mut stream, "200 OK", r#"{"state":"VISIBLE"}"#).await;
                }
            }
        }
    });

    let client = StreamLoadClient::new(StreamLoadConfig::new(
        format!("http://{addr}"),
        "serviceradar",
        "writer",
        "secret",
    ))
    .unwrap();

    let mut builder = LoadBodyBuilder::new("logs", "otel_logs", LoadFormat::NdJson, 64);
    builder.push_row(br#"{"id":"1"}"#);
    builder.push_row(br#"{"id":"2"}"#);
    let body = builder.finish().unwrap();

    let out = client
        .load("otel_logs", &body, &LoadOptions::default())
        .await
        .unwrap();
    assert_eq!(
        out,
        LoadOutcome::Committed {
            label: body.label,
            loaded_rows: 2,
            txn_id: None,
            reconciled: true,
        }
    );
    assert_eq!(put_count.load(Ordering::SeqCst), 1, "must not double-load");
    assert_eq!(state_count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn filtered_rows_return_data_rejected_and_overload_returns_error() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            while let Some(mut req) = read_http_request(&mut stream).await {
                let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                let _ = stream.flush().await;
                read_remaining_body(&mut stream, &mut req).await;
                if req.target.contains("/poison_table/") {
                    let body = r#"{"TxnId":9,"Status":"Success","NumberLoadedRows":1,"NumberFilteredRows":2,"Message":"filtered","ErrorURL":"http://be/err"}"#;
                    write_json_response(&mut stream, "200 OK", body).await;
                } else {
                    let body = r#"{"TxnId":10,"Status":"Fail","Message":"too many versions for tablet 42"}"#;
                    write_json_response(&mut stream, "200 OK", body).await;
                }
            }
        }
    });

    let client = StreamLoadClient::new(StreamLoadConfig::new(
        format!("http://{addr}"),
        "serviceradar",
        "writer",
        "secret",
    ))
    .unwrap();

    let mut builder = LoadBodyBuilder::new("logs", "poison_table", LoadFormat::NdJson, 64);
    builder.push_row(br#"{"id":"1"}"#);
    builder.push_row(br#"{"id":"bad"}"#);
    let body = builder.finish().unwrap();

    let rejected = client
        .load("poison_table", &body, &LoadOptions::default())
        .await
        .unwrap();
    assert_eq!(
        rejected,
        LoadOutcome::DataRejected {
            label: body.label,
            filtered_rows: 2,
            loaded_rows: 1,
            message: "filtered".to_owned(),
            error_url: Some("http://be/err".to_owned()),
        }
    );

    let mut adm = AdaptiveAdmission::new(AdmissionConfig {
        min_concurrency: 1,
        max_concurrency: 8,
        initial_concurrency: 4,
        success_streak_to_increase: 2,
    });
    assert!(adm.try_acquire());
    let mut overload_builder = LoadBodyBuilder::new("logs", "busy_table", LoadFormat::NdJson, 64);
    overload_builder.push_row(br#"{"id":"1"}"#);
    let overload_body = overload_builder.finish().unwrap();

    let err = client
        .load("busy_table", &overload_body, &LoadOptions::default())
        .await
        .unwrap_err();
    assert!(matches!(err, LoadError::Overload { .. }));
    assert_eq!(err.class(), LoadErrorClass::Overload);
    adm.release_error(err.class());
    assert_eq!(adm.current_limit(), 2);
}

#[tokio::test]
async fn label_already_exists_waits_for_prepare_then_visible() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    let state_calls = Arc::new(AtomicUsize::new(0));
    let state_calls_srv = state_calls.clone();

    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            while let Some(mut req) = read_http_request(&mut stream).await {
                if req.method == "PUT" {
                    let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                    let _ = stream.flush().await;
                    read_remaining_body(&mut stream, &mut req).await;
                    write_json_response(
                        &mut stream,
                        "200 OK",
                        r#"{"Status":"Label Already Exists","ExistingJobStatus":"RUNNING","Message":"Label has already been used"}"#,
                    )
                    .await;
                } else if req
                    .target
                    .starts_with("/api/serviceradar/get_load_state?label=")
                {
                    let n = state_calls_srv.fetch_add(1, Ordering::SeqCst);
                    let state = if n == 0 { "PREPARE" } else { "VISIBLE" };
                    write_json_response(
                        &mut stream,
                        "200 OK",
                        &format!(r#"{{"state":"{state}"}}"#),
                    )
                    .await;
                }
            }
        }
    });

    let mut cfg = StreamLoadConfig::new(format!("http://{addr}"), "serviceradar", "writer", "pw");
    cfg.in_flight_poll_initial = std::time::Duration::from_millis(10);
    cfg.in_flight_poll_max = std::time::Duration::from_millis(20);
    let client = StreamLoadClient::new(cfg).unwrap();

    let mut builder = LoadBodyBuilder::new("logs", "otel_logs", LoadFormat::NdJson, 64);
    builder.push_row(br#"{"id":"1"}"#);
    let body = builder.finish().unwrap();

    let out = client
        .load("otel_logs", &body, &LoadOptions::default())
        .await
        .unwrap();
    assert_eq!(
        out,
        LoadOutcome::Committed {
            label: body.label,
            loaded_rows: 1,
            txn_id: None,
            reconciled: true,
        }
    );
    assert_eq!(state_calls.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn get_load_state_rejects_redirect_to_different_port() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    tokio::spawn(async move {
        if let Ok((mut stream, _)) = listener.accept().await
            && read_http_request(&mut stream).await.is_some()
        {
            let resp = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:1/api/serviceradar/get_load_state?label=x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            let _ = stream.write_all(resp.as_bytes()).await;
            let _ = stream.flush().await;
        }
    });

    let client = StreamLoadClient::new(StreamLoadConfig::new(
        format!("http://{addr}"),
        "serviceradar",
        "writer",
        "secret",
    ))
    .unwrap();

    let err = client.get_load_state("sr-test").await.unwrap_err();
    assert!(matches!(err, LoadError::UnresolvedLabel { .. }));
}
