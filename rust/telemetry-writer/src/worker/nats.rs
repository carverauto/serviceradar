// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! NATS connection setup shared by workers and the snapshot thread.

use anyhow::{Context as _, Result};
use bytes::Bytes;

use super::WriterConfig;

pub(super) async fn connect_until_shutdown(
    config: &WriterConfig,
    role: &str,
    stop: &mut tokio::sync::watch::Receiver<bool>,
) -> Option<async_nats::Client> {
    use std::time::Duration;

    tokio::select! {
        biased;
        _ = stop.wait_for(|s| *s) => None,
        client = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match connect_nats(config, role).await {
                    Ok(client) => break client,
                    Err(err) => tracing::warn!(role, error = %format!("{err:#}"), "NATS connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(client),
    }
}

/// Connects to NATS with the configured TLS, mTLS and credentials.
async fn connect_nats(config: &WriterConfig, role: &str) -> Result<async_nats::Client> {
    let mut opts =
        async_nats::ConnectOptions::new().name(format!("tw-{}-{role}", config.replica_id));
    if let Some(ca) = &config.nats_ca_file {
        opts = opts.add_root_certificates(ca.into()).require_tls(true);
    }
    if let (Some(cert), Some(key)) = (&config.nats_cert_file, &config.nats_key_file) {
        opts = opts.add_client_certificate(cert.into(), key.into());
    }
    if config.nats_tls_first {
        opts = opts.tls_first();
    }
    if let Some(creds) = &config.nats_creds_file {
        opts = opts
            .credentials_file(creds)
            .await
            .with_context(|| format!("failed to load NATS credentials file {creds}"))?;
    }
    opts.connect(&config.nats_url)
        .await
        .with_context(|| format!("failed to connect to NATS at {}", config.nats_url))
}

pub(super) fn prost_encode_bytes<M: prost::Message>(msg: &M) -> Bytes {
    let mut buf = Vec::new();
    prost_encode_into(msg, &mut buf);
    Bytes::from(buf)
}

pub(super) fn prost_encode_into<M: prost::Message>(msg: &M, buf: &mut Vec<u8>) {
    buf.clear();
    buf.reserve(msg.encoded_len());
    msg.encode(buf)
        .expect("encoding into a Vec with reserved capacity cannot fail");
}
