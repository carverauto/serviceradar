// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation, sans-I/O and single-threaded Tokio NATS JetStream publisher.

#![forbid(unsafe_code)]

pub mod client;
pub mod id;
pub mod protocol;
pub mod slots;
pub mod tls;
pub mod worker;

pub use client::{
    AuthConfig, ConfirmedAck, INLINE_PAYLOAD_LIMIT, PublishError, PublishTicket, Publisher,
    PublisherConfig,
};
pub use id::IngressIdGenerator;
pub use tls::TlsConfig;
pub use worker::{
    EndpointSpec, MAX_INLINE_HEADERS, PeerAuthorizer, PushClient, PushClientOptions, PushError,
    PushErrorKind, SlotFuture,
};
