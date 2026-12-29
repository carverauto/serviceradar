// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::{
    net::SocketAddr,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, message::PublishMessage};
use bytes::{Buf, Bytes, BytesMut};
use http::uri::PathAndQuery;
use hyper_util::rt::TokioIo;
use tokio::time::timeout;
use tonic::{
    Status, Streaming,
    client::Grpc,
    codec::{Codec, DecodeBuf, Decoder},
    transport::{ClientTlsConfig, Endpoint},
};
use tonic_prost::ProstEncoder;
use uuid::Uuid;

use crate::{
    batch::Route,
    gnmi::{self, g_nmi_client::GNmiClient},
    projection::{self, MAX_FRAME_BYTES, Response},
    transport::Transport,
};

// Preserve the original protobuf frame. Tonic's DecodeBuf delegates
// copy_to_bytes to BytesMut, splitting off a shared view of the message.
struct Frames;

impl Codec for Frames {
    type Encode = gnmi::SubscribeRequest;
    type Decode = Bytes;
    type Encoder = ProstEncoder<Self::Encode>;
    type Decoder = Self;

    fn encoder(&mut self) -> Self::Encoder {
        ProstEncoder::default()
    }

    fn decoder(&mut self) -> Self::Decoder {
        Frames
    }
}

impl Decoder for Frames {
    type Item = Bytes;
    type Error = Status;

    fn decode(&mut self, buf: &mut DecodeBuf<'_>) -> Result<Option<Bytes>, Status> {
        Ok(Some(buf.copy_to_bytes(buf.remaining())))
    }
}

fn request(interval_ns: u64) -> gnmi::SubscribeRequest {
    let mut elem: Vec<_> = ["interfaces", "interface", "state", "counters", "in-octets"]
        .into_iter()
        .map(|name| gnmi::PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), "*".into());
    let sub = gnmi::Subscription {
        path: Some(gnmi::Path {
            origin: "openconfig".into(),
            elem,
            ..Default::default()
        }),
        mode: gnmi::SubscriptionMode::Sample as i32,
        sample_interval: interval_ns,
        ..Default::default()
    };
    let list = gnmi::SubscriptionList {
        subscription: vec![sub],
        encoding: gnmi::Encoding::Proto as i32,
        mode: gnmi::subscription_list::Mode::Stream as i32,
        ..Default::default()
    };
    gnmi::SubscribeRequest {
        request: Some(gnmi::subscribe_request::Request::Subscribe(list)),
        ..Default::default()
    }
}

pub enum Event {
    Synchronized,
    Deleted,
    Stored { sequence: u64, latency: Duration },
}

/// A single device stream. Failure or cancellation ends the session.
/// This slice never retries an unconfirmed send with a new ID.
pub struct Subscription {
    frames: Option<Streaming<Bytes>>,
    subject: async_nats::Subject,
    route: Route,
    buffer: BytesMut,
}

impl Subscription {
    /// Start the in-octets profile with verified TLS, ALPN h2 and initial values.
    pub async fn open(
        transport: Transport,
        addr: SocketAddr,
        server_name: &str,
        roots: rustls::RootCertStore,
        interval: Duration,
        route: Route,
    ) -> Result<Self> {
        let interval_ns = u64::try_from(interval.as_nanos())?;
        ensure!(interval_ns > 0, "zero sample interval");
        ensure!(!roots.is_empty(), "missing device trust roots");
        let tls = ClientTlsConfig::new()
            .domain_name(server_name)
            .trust_anchors(roots.roots);
        let endpoint = Endpoint::from_shared(format!("https://{addr}"))?
            // Limit read-ahead while the consumer is waiting for a PubAck.
            .http2_adaptive_window(false)
            .initial_connection_window_size(MAX_FRAME_BYTES as u32)
            .initial_stream_window_size(MAX_FRAME_BYTES as u32)
            .tls_config(tls)?
            .connect_timeout(Duration::from_secs(5));
        let frames = timeout(Duration::from_secs(10), async {
            let channel = endpoint
                .connect_with_connector(tower::service_fn(move |_| {
                    let transport = transport.clone();
                    async move { transport.connect(addr).await.map(TokioIo::new) }
                }))
                .await?;
            let caps = GNmiClient::new(channel.clone())
                .max_decoding_message_size(MAX_FRAME_BYTES)
                .capabilities(gnmi::CapabilityRequest::default())
                .await?
                .into_inner();
            ensure!(
                caps.supported_encodings
                    .contains(&(gnmi::Encoding::Proto as i32))
                    && caps
                        .supported_models
                        .iter()
                        .any(|model| model.name == "openconfig-interfaces"),
                "target lacks PROTO or openconfig-interfaces"
            );
            let mut client = Grpc::new(channel).max_decoding_message_size(MAX_FRAME_BYTES);
            client.ready().await?;
            Ok::<_, anyhow::Error>(
                client
                    .streaming(
                        tonic::Request::new(tokio_stream::once(request(interval_ns))),
                        PathAndQuery::from_static("/gnmi.gNMI/Subscribe"),
                        Frames,
                    )
                    .await?
                    .into_inner(),
            )
        })
        .await
        .context("gNMI session setup timed out")??;
        Ok(Self {
            frames: Some(frames),
            subject: route.subject().to_owned().into(),
            route,
            buffer: BytesMut::with_capacity(Route::MAX_BATCH_BYTES),
        })
    }

    /// Backpressure is one outstanding PubAck per device. No additional
    /// notification is read while the previous sample is unconfirmed.
    pub async fn step(&mut self, js: &jetstream::Context, stream: &str) -> Result<Event> {
        // Taking the stream also closes it if the caller cancels this future
        // while waiting on an acknowledgement. A new session must resync.
        let mut frames = self.frames.take().context("gNMI session closed")?;
        let frame = frames.message().await?.context("gNMI stream ended")?;
        let event = self.handle(frame, js, stream).await?;
        self.frames = Some(frames);
        Ok(event)
    }

    async fn handle(
        &mut self,
        frame: Bytes,
        js: &jetstream::Context,
        stream: &str,
    ) -> Result<Event> {
        let start = Instant::now();
        let received = unix_nanos()?;
        let sample = match projection::parse(&frame).map_err(anyhow::Error::msg)? {
            Response::Sync => return Ok(Event::Synchronized),
            Response::Delete => return Ok(Event::Deleted),
            Response::Sample(sample) => sample,
        };
        ensure!(
            sample.leaf == projection::Leaf::InOctets,
            "unrequested leaf"
        );
        let mut scratch = Uuid::encode_buffer();
        let id = Uuid::new_v4().simple().encode_lower(&mut scratch);
        self.route
            .encode(sample, id, received, unix_nanos()?, &mut self.buffer)
            .map_err(anyhow::Error::msg)?;
        drop(frame);
        let body = std::mem::take(&mut self.buffer).freeze();
        let message = PublishMessage::build()
            .message_id(id)
            .expected_stream(stream)
            .payload(body.clone());
        let ack = timeout(Duration::from_secs(5), async {
            js.send_publish(self.subject.clone(), message).await?.await
        })
        .await
        .context("unconfirmed gNMI publish")??;
        ensure!(
            ack.stream == stream && ack.sequence > 0,
            "unexpected gNMI PubAck"
        );
        let latency = start.elapsed();
        self.buffer = body
            .try_into_mut()
            .unwrap_or_else(|_| BytesMut::with_capacity(Route::MAX_BATCH_BYTES));
        Ok(Event::Stored {
            sequence: ack.sequence,
            latency,
        })
    }
}

fn unix_nanos() -> Result<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_nanos()
        .try_into()?)
}
