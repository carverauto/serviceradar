// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! A loopback OpenConfig target shared by the integration test and transport comparison.

use serviceradar_gnmi_collector::gnmi::{
    self, Encoding, Notification, Path, PathElem, SubscribeRequest, SubscribeResponse,
    SubscriptionMode, TypedValue, Update,
    g_nmi_server::{GNmi, GNmiServer},
    subscribe_request::Request::Subscribe,
    subscribe_response::Response as Event,
    subscription_list::Mode,
    typed_value::Value::UintVal,
};
use std::{
    net::{Ipv4Addr, SocketAddr},
    pin::Pin,
    sync::atomic::{AtomicBool, Ordering},
};
use tokio::{net::TcpListener, task::JoinHandle};
use tokio_stream::{Stream, StreamExt, wrappers::TcpListenerStream};
use tonic::{
    Request, Response, Status, Streaming,
    transport::{Identity, Server, ServerTlsConfig},
};

pub struct Peer {
    pub addr: SocketAddr,
    pub ca: Vec<u8>,
    server: JoinHandle<Result<(), tonic::transport::Error>>,
}

impl Drop for Peer {
    fn drop(&mut self) {
        self.server.abort();
    }
}

pub async fn start(count: usize) -> anyhow::Result<Peer> {
    anyhow::ensure!(count > 0, "the initial snapshot needs at least one sample");
    let key = rcgen::generate_simple_self_signed(vec!["localhost".into()])?;
    let identity = Identity::from_pem(key.cert.pem(), key.signing_key.serialize_pem());
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let addr = listener.local_addr()?;
    let service = Server::builder()
        .tls_config(ServerTlsConfig::new().identity(identity))?
        .add_service(GNmiServer::new(Target {
            count,
            discovered: AtomicBool::new(false),
        }));
    Ok(Peer {
        addr,
        ca: key.cert.der().to_vec(),
        server: tokio::spawn(service.serve_with_incoming(TcpListenerStream::new(listener))),
    })
}

struct Target {
    count: usize,
    discovered: AtomicBool,
}

#[tonic::async_trait]
impl GNmi for Target {
    async fn capabilities(
        &self,
        _: Request<gnmi::CapabilityRequest>,
    ) -> Result<Response<gnmi::CapabilityResponse>, Status> {
        self.discovered.store(true, Ordering::Relaxed);
        Ok(Response::new(gnmi::CapabilityResponse {
            supported_models: vec![gnmi::ModelData {
                name: "openconfig-interfaces".into(),
                ..Default::default()
            }],
            supported_encodings: vec![Encoding::Proto as i32],
            g_nmi_version: "0.10.0".into(),
            ..Default::default()
        }))
    }

    async fn get(
        &self,
        _: Request<gnmi::GetRequest>,
    ) -> Result<Response<gnmi::GetResponse>, Status> {
        Err(Status::unimplemented("streaming only"))
    }

    async fn set(
        &self,
        _: Request<gnmi::SetRequest>,
    ) -> Result<Response<gnmi::SetResponse>, Status> {
        Err(Status::permission_denied("read only"))
    }

    type SubscribeStream = Pin<Box<dyn Stream<Item = Result<SubscribeResponse, Status>> + Send>>;

    async fn subscribe(
        &self,
        request: Request<Streaming<SubscribeRequest>>,
    ) -> Result<Response<Self::SubscribeStream>, Status> {
        if !self.discovered.load(Ordering::Relaxed) {
            return Err(Status::failed_precondition("expected Capabilities first"));
        }
        let Some(Subscribe(list)) = request
            .into_inner()
            .message()
            .await?
            .and_then(|r| r.request)
        else {
            return Err(Status::invalid_argument("expected subscription list"));
        };
        let [sub] = list.subscription.as_slice() else {
            return Err(Status::invalid_argument("expected one subscription"));
        };
        if list.mode != Mode::Stream as i32
            || list.encoding != Encoding::Proto as i32
            || list.updates_only
            || list.prefix.is_some()
            || sub.mode != SubscriptionMode::Sample as i32
            || sub.sample_interval == 0
            || sub.path != Some(path("*"))
        {
            return Err(Status::invalid_argument(
                "expected PROTO STREAM/SAMPLE in-octets with initial snapshot",
            ));
        }

        // Build updates lazily so even long runs remain bounded by gRPC flow control.
        // Keep the stream open after the final sample, as a quiet device would.
        let events = [update(0), Event::SyncResponse(true)]
            .into_iter()
            .chain((1..self.count).map(update))
            .map(|event| SubscribeResponse {
                response: Some(event),
                ..Default::default()
            });
        // Replay 20 points every 10 ms. An unpaced peer can fill HTTP/2
        // buffers with the entire comparison stream during warmup.
        let start = tokio::time::Instant::now();
        let stream = tokio_stream::iter(events.enumerate())
            .then(move |(index, event)| async move {
                let point = index.saturating_sub(1); // Skip the sync frame.
                if point != 0 && point.is_multiple_of(20) {
                    let offset = std::time::Duration::from_millis(10 * (point / 20) as u64);
                    tokio::time::sleep_until(start + offset).await;
                }
                Ok(event)
            })
            .chain(tokio_stream::pending());
        Ok(Response::new(Box::pin(stream)))
    }
}

fn path(interface: &str) -> Path {
    let mut elem: Vec<_> = ["interfaces", "interface", "state", "counters", "in-octets"]
        .into_iter()
        .map(|name| PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), interface.into());
    Path {
        origin: "openconfig".into(),
        elem,
        ..Default::default()
    }
}

pub(super) fn update(index: usize) -> Event {
    Event::Update(Notification {
        timestamp: 1_700_000_000_000_000_000 + index as i64 * 1_000_000,
        update: vec![Update {
            path: Some(path("port/1")),
            val: Some(TypedValue {
                value: Some(UintVal(9_007_199_254_740_993 + index as u64)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    })
}
