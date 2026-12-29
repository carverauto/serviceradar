// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

pub fn probe_subject(pool_id: &str) -> String {
    format!("{PROBE_SUBJECT_PREFIX}.{pool_id}")
}

pub fn probe_queue_group(pool_id: &str) -> String {
    format!("gnmi-probe-{pool_id}")
}

#[derive(Debug, Serialize, Deserialize, Default)]
pub struct ProbeRequest {
    #[serde(default)]
    pub schema: Option<String>,
    #[serde(default)]
    pub pool_id: Option<String>,
    pub endpoint: String,
    #[serde(default)]
    pub device_uid: Option<String>,
    #[serde(default)]
    pub tls_mode: Option<String>,
    #[serde(default)]
    pub server_name: Option<String>,
    #[serde(default)]
    pub credential_grant_id: Option<String>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Serialize)]
struct ProbeErrorResponse {
    supported: bool,
    has_proto: bool,
    openconfig_interfaces_supported: bool,
    supported_models: Vec<crate::config::CapabilitiesModel>,
    gnmi_version: String,
    latency_ms: u64,
    error_code: String,
    error_detail: String,
}

pub(super) async fn run_probe_responder(
    config: &DaemonConfig,
    nats_cfg: &ValidatedNatsEndpoint,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let subject = probe_subject(&config.pool_id);
    let queue_group = probe_queue_group(&config.pool_id);
    loop {
        let Some(client) = connect_nats_until_shutdown(config, nats_cfg, "probe", &mut stop).await
        else {
            return Ok(());
        };
        let sub_res = tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => return Ok(()),
            res = client.queue_subscribe(subject.clone(), queue_group.clone()) => res,
        };
        let sub = match sub_res {
            Ok(s) => s,
            Err(err) => {
                warn!(subject = %subject, queue_group = %queue_group, error = %err, "failed to subscribe probe subject");
                tokio::select! {
                    _ = stop.wait_for(|&s| s) => return Ok(()),
                    _ = tokio::time::sleep(Duration::from_secs(1)) => continue,
                }
            }
        };
        info!(subject = %subject, queue_group = %queue_group, "listening for gNMI Capabilities probe requests");
        if let Err(err) = serve_probe_requests(config, &client, sub, &mut stop).await {
            error!(error = %format!("{err:#}"), "failed to prepare gNMI probe responder");
            return Err(err);
        }
        if *stop.borrow() || stop.has_changed().is_err() {
            return Ok(());
        }
    }
}

/// Process a pool queue subscription, draining bounded in-flight scans at shutdown.
pub async fn serve_probe_requests(
    config: &DaemonConfig,
    client: &async_nats::Client,
    mut sub: async_nats::Subscriber,
    stop: &mut watch::Receiver<bool>,
) -> Result<()> {
    let endpoint = ValidatedNatsEndpoint::parse(config)?;
    let link = events::ProbeLink::pooled(&endpoint);
    let events = &link;
    // Apply backpressure at the subscription before retaining a request or
    // dialing a target. A stalled store must not create unbounded tasks.
    let mut active = futures::stream::FuturesUnordered::new();
    loop {
        tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => break,
            Some(()) = active.next(), if !active.is_empty() => {},
            () = events.drive_idle() => {},
            msg = sub.next() => {
                let Some(msg) = msg else {break};
                if active.len() >= MAX_CONCURRENT_PROBES {
                    if let Some(reply) = msg.reply {
                        let body = serde_json::to_vec(&ProbeErrorResponse {
                            supported: false,
                            has_proto: false,
                            openconfig_interfaces_supported: false,
                            supported_models: Vec::new(),
                            gnmi_version: String::new(),
                            latency_ms: 0,
                            error_code: "probe_busy".to_owned(),
                            error_detail: "max concurrent gNMI Capabilities probes reached".to_owned(),
                        })
                        .unwrap_or_default();
                        let _ = client.publish(reply, body.into()).await;
                    }
                    continue;
                }
                active.push(async move {
                    handle_probe_message(config,client,events,&msg.payload,msg.reply).await;
                });
            }
        }
    }
    drop(sub);
    while active.next().await.is_some() {}
    Ok(())
}

/// Report capability support and persistence separately. Only the report
/// belongs to the public request/reply and CLI JSON contracts.
pub async fn run_probe_and_emit(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    req: &ProbeRequest,
) -> (CapabilitiesReport, Result<jetstream_push::ConfirmedAck>) {
    let report = probe_report(config, nats_client, req).await;
    let outcome = match ValidatedNatsEndpoint::parse(config) {
        Ok(endpoint) => {
            events::publish_probe(&events::ProbeLink::new(&endpoint), config, req, &report).await
        }
        Err(e) => Err(e),
    };
    (report, outcome)
}

async fn probe_report(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    req: &ProbeRequest,
) -> CapabilitiesReport {
    let timeout_dur = Duration::from_millis(
        req.timeout_ms
            .unwrap_or(5_000)
            .clamp(100, MAX_PROBE_TIMEOUT_MS),
    );
    let started = Instant::now();
    match execute_probe_request(config, nats_client, req, timeout_dur).await {
        Ok(r) => r,
        Err(err) => CapabilitiesReport {
            endpoint: req.endpoint.clone(),
            supported: false,
            has_proto: false,
            openconfig_interfaces_supported: false,
            openconfig_qos: false,
            openconfig_platform_transceiver: false,
            wjh_supported: false,
            supported_encodings: Vec::new(),
            supported_models: Vec::new(),
            gnmi_version: String::new(),
            latency_ms: started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64,
            error_code: Some("probe_failed".to_owned()),
            error_detail: Some(err.to_string()),
        },
    }
}

async fn handle_probe_message(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    events: &events::ProbeLink<'_>,
    payload: &[u8],
    reply_to: Option<async_nats::Subject>,
) {
    let req: ProbeRequest = match serde_json::from_slice(payload) {
        Ok(r) => r,
        Err(err) => {
            if let Some(reply) = reply_to {
                let body = serde_json::to_vec(&ProbeErrorResponse {
                    supported: false,
                    has_proto: false,
                    openconfig_interfaces_supported: false,
                    supported_models: Vec::new(),
                    gnmi_version: String::new(),
                    latency_ms: 0,
                    error_code: "invalid_probe_request".to_owned(),
                    error_detail: format!("invalid probe request JSON: {err}"),
                })
                .unwrap_or_default();
                if let Err(err) = nats_client.publish(reply, body.into()).await {
                    warn!(error = %err, "failed to send gNMI probe reply");
                }
            }
            return;
        }
    };

    // Core owns transport errors. Never let a slow event ACK make a
    // completed probe appear to have timed out on the control plane.
    let report = probe_report(config, nats_client, &req).await;

    if let Some(reply) = reply_to
        && let Ok(body) = serde_json::to_vec(&report)
        && let Err(err) = nats_client.publish(reply, body.into()).await
    {
        warn!(error = %err, "failed to send gNMI probe reply");
    }
    if let Err(err) = events::publish_probe(events, config, &req, &report).await {
        error!(error = %format!("{err:#}"), "gNMI probe completed but scan event delivery failed");
    }
}

async fn execute_probe_request(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    req: &ProbeRequest,
    timeout_dur: Duration,
) -> Result<CapabilitiesReport> {
    if let Some(schema) = req.schema.as_deref() {
        ensure!(
            schema == PROBE_REQUEST_SCHEMA_V1,
            "unexpected capabilities probe request schema '{schema}'"
        );
    }
    let redeemed = if let Some(grant_id) = req
        .credential_grant_id
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    {
        let redeem_req = RedeemCredentialRequest {
            component_id: &config.replica_id,
            grant_id,
            device_uid: req.device_uid.as_deref().unwrap_or(&req.endpoint),
            endpoint: &req.endpoint,
            pool_id: req.pool_id.as_deref().unwrap_or(&config.pool_id),
        };
        let (cred, _ttl) = redeem_credential(nats_client, &redeem_req, timeout_dur)
            .await
            .map_err(|e| anyhow::anyhow!("{e}"))?;
        Some(cred)
    } else {
        None
    };

    let addr = tokio::net::lookup_host(&req.endpoint)
        .await
        .with_context(|| format!("resolve probe target '{}'", req.endpoint))?
        .next()
        .with_context(|| format!("no address resolved for '{}'", req.endpoint))?;
    let server_name = req
        .server_name
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| {
            redeemed
                .as_ref()
                .and_then(|r| r.tls_server_name.as_deref())
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_else(|| {
            req.endpoint
                .rsplit_once(':')
                .map_or(req.endpoint.as_str(), |(h, _)| h)
        });
    let inline_ca = req
        .ca_pem
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| redeemed.as_ref().and_then(|r| r.ca_pem.as_deref()))
        .map(str::as_bytes);
    let roots = load_root_store(inline_ca, config.nats_ca_file.as_deref())?;
    let identity = redeemed.as_ref().and_then(|r| r.client_identity_pem());
    let auth = redeemed.as_ref().and_then(|r| r.grpc_auth());
    probe_capabilities(
        addr,
        server_name,
        roots,
        identity,
        auth.as_ref(),
        timeout_dur,
    )
    .await
}
