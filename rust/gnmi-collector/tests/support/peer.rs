// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Loopback OpenConfig targets for the end-to-end JetStream integration tests.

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
    future::Future,
    net::{Ipv4Addr, SocketAddr},
    pin::Pin,
    sync::atomic::{AtomicBool, Ordering},
    task::{Context, Poll},
    time::Duration,
};
use tokio::{net::TcpListener, task::JoinHandle, time::Sleep};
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

pub enum Scenario {
    Simple(usize),
    Delayed {
        delay: Duration,
    },
    MultiUpdateAtomic {
        first_batch: usize,
        oversized_batch: usize,
    },
}

pub async fn start(count: usize) -> anyhow::Result<Peer> {
    anyhow::ensure!(count > 0, "the initial snapshot needs at least one sample");
    start_scenario(Scenario::Simple(count)).await
}

pub async fn start_scenario(scenario: Scenario) -> anyhow::Result<Peer> {
    let key = rcgen::generate_simple_self_signed(vec!["localhost".into()])?;
    let identity = Identity::from_pem(key.cert.pem(), key.signing_key.serialize_pem());
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let addr = listener.local_addr()?;
    let service = Server::builder()
        .tls_config(ServerTlsConfig::new().identity(identity))?
        .add_service(GNmiServer::new(Target {
            scenario,
            discovered: AtomicBool::new(false),
        }));
    Ok(Peer {
        addr,
        ca: key.cert.der().to_vec(),
        server: tokio::spawn(service.serve_with_incoming(TcpListenerStream::new(listener))),
    })
}

struct Target {
    scenario: Scenario,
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
        if list.mode != Mode::Stream as i32
            || list.encoding != Encoding::Proto as i32
            || list.updates_only
            || list.prefix.is_some()
            || list.subscription.is_empty()
        {
            return Err(Status::invalid_argument("invalid subscription list"));
        }
        for sub in &list.subscription {
            if sub.mode != SubscriptionMode::Sample as i32 || sub.sample_interval == 0 {
                return Err(Status::invalid_argument("invalid subscription entry"));
            }
        }

        let wrap = |event| {
            Ok(SubscribeResponse {
                response: Some(event),
                ..Default::default()
            })
        };

        match &self.scenario {
            Scenario::Simple(count) => {
                if list.subscription.len() != 1
                    || list.subscription[0].path != Some(leaf_path("*", "in-octets"))
                {
                    return Err(Status::invalid_argument(
                        "expected PROTO STREAM/SAMPLE in-octets with initial snapshot",
                    ));
                }
                let events = [update(0), Event::SyncResponse(true)]
                    .into_iter()
                    .chain((1..*count).map(update))
                    .map(wrap);
                Ok(Response::new(Box::pin(
                    tokio_stream::iter(events).chain(tokio_stream::pending()),
                )))
            }
            Scenario::Delayed { delay } => {
                let stream = DelayedPair {
                    sent_first: false,
                    sent_second: false,
                    sent_sync: false,
                    sleep: Box::pin(tokio::time::sleep(*delay)),
                };
                Ok(Response::new(Box::pin(stream)))
            }
            Scenario::MultiUpdateAtomic {
                first_batch,
                oversized_batch,
            } => {
                if list.subscription.len() != 3 {
                    return Err(Status::invalid_argument(
                        "expected 3-leaf standard interface subscription",
                    ));
                }
                let events = [
                    multi_update(*first_batch),
                    multi_update(*oversized_batch),
                    Event::SyncResponse(true),
                ]
                .into_iter()
                .map(wrap);
                Ok(Response::new(Box::pin(
                    tokio_stream::iter(events).chain(tokio_stream::pending()),
                )))
            }
        }
    }
}

fn leaf_path(interface: &str, leaf: &str) -> Path {
    let mut names = vec!["interfaces", "interface", "state"];
    if leaf != "mtu" {
        names.push("counters");
    }
    names.push(leaf);
    let mut elem: Vec<_> = names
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
            path: Some(leaf_path("port/1", "in-octets")),
            val: Some(TypedValue {
                value: Some(UintVal(9_007_199_254_740_993 + index as u64)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    })
}

pub(super) fn multi_update(count: usize) -> Event {
    let mut updates = Vec::with_capacity(count);
    for i in 0..count {
        let (leaf, val) = match i % 3 {
            0 => ("in-octets", 1_000 + i as u64),
            1 => ("out-octets", 2_000 + i as u64),
            _ => ("mtu", 1500),
        };
        let iface = format!("port/{}", i / 3 + 1);
        updates.push(Update {
            path: Some(leaf_path(&iface, leaf)),
            val: Some(TypedValue {
                value: Some(UintVal(val)),
            }),
            ..Default::default()
        });
    }
    Event::Update(Notification {
        timestamp: 1_700_000_000_000_000_000,
        atomic: true,
        update: updates,
        ..Default::default()
    })
}

struct DelayedPair {
    sent_first: bool,
    sent_second: bool,
    sent_sync: bool,
    sleep: Pin<Box<Sleep>>,
}

impl Stream for DelayedPair {
    type Item = Result<SubscribeResponse, Status>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        if !self.sent_first {
            self.sent_first = true;
            return Poll::Ready(Some(Ok(SubscribeResponse {
                response: Some(update(0)),
                ..Default::default()
            })));
        }
        if !self.sent_second {
            return match self.sleep.as_mut().poll(cx) {
                Poll::Pending => Poll::Pending,
                Poll::Ready(()) => {
                    self.sent_second = true;
                    Poll::Ready(Some(Ok(SubscribeResponse {
                        response: Some(update(1)),
                        ..Default::default()
                    })))
                }
            };
        }
        if !self.sent_sync {
            self.sent_sync = true;
            return Poll::Ready(Some(Ok(SubscribeResponse {
                response: Some(Event::SyncResponse(true)),
                ..Default::default()
            })));
        }
        Poll::Pending
    }
}
