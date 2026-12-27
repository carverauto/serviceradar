use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
use tokio::sync::Mutex;

use super::fake_server::{RecordedRequest, read_http_request, read_remaining_body};
use crate::http_conn::ParsedUrl;
use crate::{
    LoadBodyBuilder, LoadError, LoadErrorClass, LoadFormat, LoadOptions, LoadOutcome,
    StreamLoadClient, StreamLoadConfig,
};

struct StaticServer {
    addr: SocketAddr,
    conns: Arc<AtomicUsize>,
}

async fn spawn_static_server(response: String) -> StaticServer {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let conns = Arc::new(AtomicUsize::new(0));
    let conns_srv = conns.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            conns_srv.fetch_add(1, Ordering::SeqCst);
            let response = response.clone();
            tokio::spawn(async move {
                while read_http_request(&mut stream).await.is_some() {
                    let _ = stream.write_all(response.as_bytes()).await;
                    let _ = stream.flush().await;
                }
            });
        }
    });
    StaticServer { addr, conns }
}

fn client_for(addr: SocketAddr) -> StreamLoadClient {
    let mut cfg = StreamLoadConfig::new(format!("http://{addr}"), "telemetry", "writer", "pw");
    cfg.max_attempts = 1;
    StreamLoadClient::new(cfg).unwrap()
}

fn transient_message(err: LoadError) -> String {
    match err {
        LoadError::Transient { message, .. } => message,
        other => panic!("expected Transient, got {other:?}"),
    }
}

#[tokio::test]
async fn chunk_size_overflow_returns_error_instead_of_panicking() {
    for size_line in ["ffffffffffffffff", "10000000000000000", "+1", ""] {
        let server = spawn_static_server(format!(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{size_line}\r\n"
        ))
        .await;
        let err = client_for(server.addr)
            .get_load_state("sr-chunk")
            .await
            .unwrap_err();
        let message = transient_message(err);
        assert!(
            message.contains("chunk"),
            "size line {size_line:?} produced {message}"
        );
    }
}

#[tokio::test]
async fn oversized_response_body_and_chunk_line_are_rejected() {
    let server =
        spawn_static_server("HTTP/1.1 200 OK\r\nContent-Length: 999999999\r\n\r\n".to_owned())
            .await;
    let message = transient_message(
        client_for(server.addr)
            .get_load_state("sr-big")
            .await
            .unwrap_err(),
    );
    assert!(message.contains("exceeds limit"), "{message}");

    let long_line = "a".repeat(20_000);
    let server = spawn_static_server(format!(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1;{long_line}\r\n"
    ))
    .await;
    let message = transient_message(
        client_for(server.addr)
            .get_load_state("sr-line")
            .await
            .unwrap_err(),
    );
    assert!(message.contains("exceeds limit"), "{message}");
}

#[tokio::test]
async fn connection_reuse_follows_http_version_defaults() {
    let body = r#"{"state":"VISIBLE"}"#;
    let cases = [
        ("HTTP/1.0 200 OK", "", 2),
        ("HTTP/1.0 200 OK", "Connection: keep-alive\r\n", 1),
        ("HTTP/1.1 200 OK", "", 1),
        ("HTTP/1.1 200 OK", "Connection: close\r\n", 2),
    ];
    for (status_line, extra, expected_conns) in cases {
        let server = spawn_static_server(format!(
            "{status_line}\r\nContent-Length: {}\r\n{extra}\r\n{body}",
            body.len()
        ))
        .await;
        let client = client_for(server.addr);
        for _ in 0..2 {
            assert!(
                client
                    .get_load_state("sr-reuse")
                    .await
                    .unwrap()
                    .is_committed()
            );
        }
        assert_eq!(
            server.conns.load(Ordering::SeqCst),
            expected_conns,
            "{status_line} with {extra:?}"
        );
    }
}

#[test]
fn https_to_http_redirect_is_rejected() {
    let fe =
        ParsedUrl::parse("https://fe01.example.com:8030/api/telemetry/logs/_stream_load").unwrap();
    assert!(
        fe.resolve_redirect("http://be01.example.com:8040/api/telemetry/logs/_stream_load")
            .is_err()
    );
    let tls_hop = fe
        .resolve_redirect("https://be01.example.com:8040/api/telemetry/logs/_stream_load")
        .unwrap();
    assert_eq!(tls_hop.host_header(), "be01.example.com:8040");

    let plain = ParsedUrl::parse("http://fe01.example.com:8030/api/x").unwrap();
    assert!(
        plain
            .resolve_redirect("https://be01.example.com/api/x")
            .is_ok()
    );
    assert!(
        plain
            .resolve_redirect("http://be01.example.com/api/x")
            .is_ok()
    );
}

#[test]
fn ipv6_literals_are_bracketed_in_addresses_and_host_header() {
    let v6 = ParsedUrl::parse("http://[2001:db8::10]:8030/api/x").unwrap();
    assert_eq!(v6.authority.host, "2001:db8::10");
    assert_eq!(v6.authority.socket_addr(), "[2001:db8::10]:8030");
    assert_eq!(v6.host_header(), "[2001:db8::10]:8030");

    let v6_default = ParsedUrl::parse("https://[2001:db8::10]/api/x").unwrap();
    assert_eq!(v6_default.authority.socket_addr(), "[2001:db8::10]:443");
    assert_eq!(v6_default.host_header(), "[2001:db8::10]");

    let v4 = ParsedUrl::parse("http://192.0.2.10:8030/api/x").unwrap();
    assert_eq!(v4.authority.socket_addr(), "192.0.2.10:8030");
    assert_eq!(v4.host_header(), "192.0.2.10:8030");

    let hop = v6.resolve_redirect("/api/y").unwrap();
    assert_eq!(hop.authority.socket_addr(), "[2001:db8::10]:8030");
}

#[tokio::test]
async fn redirect_exhaustion_is_transient_not_data_error() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let hits = Arc::new(AtomicUsize::new(0));
    let hits_srv = hits.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            if let Some(req) = read_http_request(&mut stream).await {
                hits_srv.fetch_add(1, Ordering::SeqCst);
                let resp = format!(
                    "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://{addr}{}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    req.target
                );
                let _ = stream.write_all(resp.as_bytes()).await;
                let _ = stream.flush().await;
            }
        }
    });

    let mut cfg = StreamLoadConfig::new(format!("http://{addr}"), "telemetry", "writer", "pw");
    cfg.max_attempts = 1;
    cfg.max_redirects = 1;
    let client = StreamLoadClient::new(cfg).unwrap();
    let mut builder = LoadBodyBuilder::new("logs", "otel_logs", LoadFormat::NdJson, 64);
    builder.push_row(br#"{"id":"1"}"#);
    let body = builder.finish().unwrap();

    let err = client
        .load("otel_logs", &body, &LoadOptions::default())
        .await
        .unwrap_err();
    assert_eq!(err.class(), LoadErrorClass::Transient);
    assert!(transient_message(err).contains("too many redirects"));
    assert_eq!(hits.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn overload_during_reconcile_stays_overload() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            while let Some(mut req) = read_http_request(&mut stream).await {
                if req.method == "PUT" {
                    let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                    let _ = stream.flush().await;
                    read_remaining_body(&mut stream, &mut req).await;
                    break;
                }
                let resp = "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 2\r\n\r\n{}";
                let _ = stream.write_all(resp.as_bytes()).await;
                let _ = stream.flush().await;
            }
        }
    });

    let client = client_for(addr);
    let mut builder = LoadBodyBuilder::new("logs", "otel_logs", LoadFormat::NdJson, 64);
    builder.push_row(br#"{"id":"1"}"#);
    let body = builder.finish().unwrap();

    let err = client
        .load("otel_logs", &body, &LoadOptions::default())
        .await
        .unwrap_err();
    assert!(
        matches!(
            err,
            LoadError::Overload {
                status: Some(429),
                ..
            }
        ),
        "{err:?}"
    );
    assert_eq!(err.class(), LoadErrorClass::Overload);
}

#[tokio::test]
async fn csv_separators_are_hex_encoded_and_crlf_headers_rejected() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let seen: Arc<Mutex<Vec<RecordedRequest>>> = Arc::new(Mutex::new(Vec::new()));
    let seen_srv = seen.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            while let Some(mut req) = read_http_request(&mut stream).await {
                let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                let _ = stream.flush().await;
                read_remaining_body(&mut stream, &mut req).await;
                seen_srv.lock().await.push(req);
                let body = r#"{"TxnId":7,"Status":"Success","NumberLoadedRows":2}"#;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(resp.as_bytes()).await;
                let _ = stream.flush().await;
            }
        }
    });

    let client = client_for(addr);
    let format = LoadFormat::Csv {
        column_separator: "\u{1f}".to_owned(),
        row_delimiter: "\u{1e}".to_owned(),
    };
    let mut builder = LoadBodyBuilder::new("metrics", "cpu_metrics", format, 128);
    builder.push_row("2026-01-01 00:00:00\u{1f}host01.example.com\u{1f}0.5".as_bytes());
    builder.push_row("2026-01-01 00:00:01\u{1f}host02.example.com\u{1f}0.7".as_bytes());
    let body = builder.finish().unwrap();
    let opts = LoadOptions {
        columns: Some(vec![
            "ts".to_owned(),
            "partition".to_owned(),
            "host_name".to_owned(),
            "value".to_owned(),
            "created_at='2026-01-01 00:00:00'".to_owned(),
        ]),
        ..LoadOptions::default()
    };

    let out = client.load("cpu_metrics", &body, &opts).await.unwrap();
    assert!(matches!(out, LoadOutcome::Committed { loaded_rows: 2, .. }));
    {
        let reqs = seen.lock().await;
        assert_eq!(reqs.len(), 1);
        let headers = &reqs[0].headers;
        assert_eq!(headers["column_separator"], r"\x1f");
        assert_eq!(headers["row_delimiter"], r"\x1e");
        assert_eq!(
            headers["columns"],
            "`ts`,`partition`,`host_name`,`value`,`created_at`='2026-01-01 00:00:00'"
        );
        assert_eq!(headers["format"], "csv");
        assert!(!headers.contains_key("escape"));
        assert!(!headers.contains_key("enclose"));
    }

    let injected = LoadOptions {
        extra_headers: vec![("x-note".to_owned(), "a\r\nlabel: forged".to_owned())],
        ..LoadOptions::default()
    };
    let err = client
        .load("cpu_metrics", &body, &injected)
        .await
        .unwrap_err();
    assert!(matches!(err, LoadError::InvalidHeader(_)), "{err:?}");

    let bad_name = LoadOptions {
        extra_headers: vec![("x note".to_owned(), "ok".to_owned())],
        ..LoadOptions::default()
    };
    let err = client
        .load("cpu_metrics", &body, &bad_name)
        .await
        .unwrap_err();
    assert!(matches!(err, LoadError::InvalidHeader(_)), "{err:?}");
    assert_eq!(seen.lock().await.len(), 1);
}
