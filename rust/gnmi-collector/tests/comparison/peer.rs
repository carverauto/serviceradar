// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! A loopback TLS gNMI peer with synchronized bursts across all subscribers.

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
    time::{Duration, Instant},
};
use tokio::{net::TcpListener, sync::watch, task::JoinHandle, time::sleep_until};
use tokio_stream::{Stream, StreamExt, wrappers::TcpListenerStream};
use tonic::{
    Request, Response, Status, Streaming,
    transport::{Identity, Server, ServerTlsConfig},
};

pub struct Peer {
    pub addr: SocketAddr,
    server: JoinHandle<Result<(), tonic::transport::Error>>,
}

impl Drop for Peer {
    fn drop(&mut self) {
        self.server.abort();
    }
}

const TIMESTAMP: i64 = 1_700_000_000_000_000_000;
const INTERVAL_NS: i64 = 1_000_000_000;

pub async fn start(
    device: usize,
    identity: Identity,
    ports: usize,
    rounds: usize,
    updates_per_notif: usize,
    start: watch::Receiver<Option<Instant>>,
) -> anyhow::Result<Peer> {
    anyhow::ensure!(
        updates_per_notif > 0 && ports.is_multiple_of(updates_per_notif),
        "updates_per_notif must divide ports"
    );
    // CLI bounds ensure disjoint ranges, including the initial snapshot.
    let first = FIRST_COUNTER + device as u64 * 1_000_000;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let addr = listener.local_addr()?;
    let service = Server::builder()
        .tls_config(ServerTlsConfig::new().identity(identity))?
        .add_service(GNmiServer::new(Target {
            first,
            ports,
            rounds,
            updates_per_notif,
            start,
        }));
    Ok(Peer {
        addr,
        server: tokio::spawn(service.serve_with_incoming(TcpListenerStream::new(listener))),
    })
}

struct Target {
    first: u64,
    ports: usize,
    rounds: usize,
    updates_per_notif: usize,
    start: watch::Receiver<Option<Instant>>,
}

#[tonic::async_trait]
impl GNmi for Target {
    async fn capabilities(
        &self,
        _: Request<gnmi::CapabilityRequest>,
    ) -> Result<Response<gnmi::CapabilityResponse>, Status> {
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
            || sub.sample_interval != INTERVAL_NS as u64
            || sub.path != Some(path("*"))
        {
            eprintln!("unexpected subscription {list:?}");
            return Err(Status::invalid_argument(
                "expected PROTO STREAM/SAMPLE in-octets with initial snapshot",
            ));
        }

        // Finish the initial snapshot before the driver opens the start gate.
        // Generate records as the connection has credit, without a queue per port.
        let first = self.first;
        let initial = tokio_stream::iter([update(first, 1, 0), Event::SyncResponse(true)])
            .map(|event| Ok(response(event)));
        let ports = self.ports;
        let rounds = self.rounds;
        let updates_per_notif = self.updates_per_notif;
        let notifs_per_round = ports / updates_per_notif;
        let total_notifs = notifs_per_round * rounds;
        let signal = self.start.clone();
        let bursts = tokio_stream::iter(0..total_notifs).then(move |n| {
            let round = n / notifs_per_round;
            let chunk = n % notifs_per_round;
            let gate = (chunk == 0).then(|| signal.clone());
            async move {
                if let Some(mut gate) = gate {
                    // Deadlines stay anchored to the scheduled start even if
                    // an earlier burst was delayed by flow control.
                    let epoch = gate
                        .wait_for(Option::is_some)
                        .await
                        .map_err(|_| Status::cancelled("start signal closed"))?
                        .ok_or_else(|| Status::internal("missing burst start"))?;
                    let deadline = epoch + Duration::from_secs(round as u64);
                    if deadline > Instant::now() {
                        sleep_until(deadline.into()).await;
                    }
                }
                let start_idx = round * ports + chunk * updates_per_notif;
                let mut updates = Vec::with_capacity(updates_per_notif);
                for offset in 0..updates_per_notif {
                    let i = start_idx + offset;
                    let port = i % ports + 1;
                    updates.push(Update {
                        path: Some(path(&format!("port/{port}"))),
                        val: Some(TypedValue {
                            value: Some(UintVal(first + i as u64 + 1)),
                        }),
                        ..Default::default()
                    });
                }
                Ok(response(Event::Update(Notification {
                    timestamp: TIMESTAMP + (round + 1) as i64 * INTERVAL_NS,
                    update: updates,
                    ..Default::default()
                })))
            }
        });
        let stream = initial.chain(bursts).chain(tokio_stream::pending());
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

fn response(event: Event) -> SubscribeResponse {
    SubscribeResponse {
        response: Some(event),
        ..Default::default()
    }
}

const FIRST_COUNTER: u64 = 9_007_199_254_740_993;

fn update(counter: u64, port: usize, second: usize) -> Event {
    Event::Update(Notification {
        timestamp: TIMESTAMP + second as i64 * INTERVAL_NS,
        update: vec![Update {
            path: Some(path(&format!("port/{port}"))),
            val: Some(TypedValue {
                value: Some(UintVal(counter)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    })
}
