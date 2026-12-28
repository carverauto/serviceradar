//! Binary-only BMP inputs. Serialize metadata once, at the row boundary.
use super::*;
use prost::Message;
use serviceradar_telemetry_proto::{BmpPeerEvent, BmpPeerSessionInput};
use std::fmt::Write as _;
use std::net::IpAddr;

pub(super) fn transform(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let mut session = None;
    let fields = if msg
        .subject
        .strip_prefix("arancini.updates.")
        .is_some_and(|suffix| !suffix.is_empty())
    {
        decode_route(
            msg.payload,
            msg.received_at_us,
            &mut arena.scratch_str,
            &mut arena.scratch_bytes,
        )
    } else if msg
        .subject
        .strip_prefix("arancini.peers.")
        .is_some_and(|suffix| !suffix.is_empty())
    {
        decode_peer(msg, &mut arena.scratch_bytes, &mut session)
    } else {
        Err(anyhow::anyhow!("unexpected Arancini subject"))
    };
    let fields = match fields {
        Ok(fields) => fields,
        Err(error) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_bmp_wire".into(),
                detail: error.to_string(),
            });
        }
    };

    let metadata = crate::transforms::logs::nul::replace_json_nul_cow(fields.metadata);
    let observed_at_us = fields.observed_at_us;
    let event_id_bytes =
        deterministic_uuid_v7_bytes(timestamp_ms_from_micros(observed_at_us), msg.payload);
    let outcome = write_signal(
        msg,
        ctx,
        sinks,
        outputs,
        &mut arena.event_endpoints,
        Signal {
            event_id_bytes,
            observed_at_us,
            is_bmp: true,
            event_type: fields.kind,
            severity_id: 1,
            router_id: None,
            router_ip: Some(fields.router),
            peer_ip: Some(fields.peer),
            peer_asn: Some(fields.asn),
            local_asn: fields.local_asn,
            prefix: fields.prefix,
            src_ip: Some(fields.peer),
            message: "bmp routing signal",
            device_id: None,
            fallback_uid: Some(fields.router),
            compact_json: &metadata,
            raw_json: &metadata,
        },
    )?;

    if outcome == TransformOutcome::Stored
        && let Some(event) = session
    {
        let block = u32::from(block_for_key(&event.router_addr));
        outputs.state_inputs.push(make_state_input(
            msg,
            StateFamily::BmpPeerSession,
            format!(
                "bmp:peer:{}:{}:{}",
                event.router_addr, event.peer_addr, msg.stream_seq
            ),
            block,
            state_input::Payload::BmpPeerSessionInput(BmpPeerSessionInput {
                router_id: event.router_addr.clone(),
                peer_ip: event.peer_addr.clone(),
                peer_as: event.peer_asn,
                session_state: event.state.clone(),
                confidence: "live".into(),
                observed_at_ns: event.timestamp_ns,
                event: Some(event),
            }),
        ));
    }
    Ok(outcome)
}

struct Fields<'a> {
    metadata: &'a str,
    router: &'a str,
    peer: &'a str,
    asn: u32,
    local_asn: Option<u32>,
    prefix: Option<&'a str>,
    kind: &'static str,
    observed_at_us: i64,
}

fn decode_route<'a>(
    bytes: &[u8],
    received_at_us: i64,
    text: &'a mut String,
    metadata: &'a mut Vec<u8>,
) -> anyhow::Result<Fields<'a>> {
    let route = crate::arancini::decode(bytes, metadata)?;
    text.clear();
    write!(text, "{}", route.router)?;
    let end_router = text.len();
    write!(text, "{}", route.peer)?;
    let end_peer = text.len();
    write!(text, "{}/{}", route.prefix, route.prefix_len)?;
    Ok(Fields {
        metadata: std::str::from_utf8(metadata)?,
        router: &text[..end_router],
        peer: &text[end_router..end_peer],
        asn: route.asn,
        local_asn: None,
        prefix: Some(&text[end_peer..]),
        kind: if route.announced {
            "route_update"
        } else {
            "route_withdraw"
        },
        observed_at_us: route.observed_at_us.unwrap_or(received_at_us),
    })
}

fn decode_peer<'a>(
    msg: &MessageView<'_>,
    metadata: &'a mut Vec<u8>,
    session: &'a mut Option<BmpPeerEvent>,
) -> anyhow::Result<Fields<'a>> {
    let event = session.insert(BmpPeerEvent::decode(msg.payload)?);
    let kind = match event.state.as_str() {
        "up" => "peer_up",
        "down" => "peer_down",
        _ => anyhow::bail!("invalid BMP peer state"),
    };
    event.router_addr.parse::<IpAddr>()?;
    event.peer_addr.parse::<IpAddr>()?;
    anyhow::ensure!(
        !event.connection_id.trim().is_empty(),
        "missing BMP connection id"
    );
    anyhow::ensure!(
        matches!(
            event.peer_type.as_str(),
            "global" | "rd" | "local" | "local_rib"
        ),
        "invalid BMP peer type"
    );
    anyhow::ensure!(event.timestamp_ns > 0, "missing BMP peer timestamp");
    #[derive(serde::Serialize)]
    struct Metadata<'a> {
        #[serde(flatten)]
        event: &'a BmpPeerEvent,
        timestamp: chrono::DateTime<chrono::Utc>,
    }
    let timestamp = chrono::DateTime::from_timestamp_nanos(event.timestamp_ns);
    metadata.clear();
    serde_json::to_writer(&mut *metadata, &Metadata { event, timestamp })?;
    Ok(Fields {
        metadata: std::str::from_utf8(metadata)?,
        router: &event.router_addr,
        peer: &event.peer_addr,
        asn: event.peer_asn,
        local_asn: event.local_asn,
        prefix: None,
        kind,
        observed_at_us: timestamp.timestamp_micros(),
    })
}
