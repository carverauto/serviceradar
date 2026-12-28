use super::{Signal, TransformContext, non_empty_trimmed};

#[derive(serde::Serialize)]
struct Endpoint<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    ip: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    asn: Option<u32>,
}

#[derive(serde::Serialize)]
struct Device<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    uid: Option<&'a str>,
}

/// Both fragments live in the worker's reusable buffer until the row is written.
pub(super) fn encode<'a>(
    buf: &'a mut Vec<u8>,
    ctx: &TransformContext<'_>,
    partition: &str,
    signal: &Signal<'_>,
) -> (&'a str, &'a str) {
    buf.clear();
    serde_json::to_writer(
        &mut *buf,
        &Endpoint {
            ip: non_empty_trimmed(signal.src_ip),
            asn: signal.peer_asn,
        },
    )
    .expect("endpoint serialization");
    let split = buf.len();
    let snapshot = ctx.snapshots.device_attribution.load();
    let uid = signal
        .device_id
        .or_else(|| {
            let snap = snapshot.as_ref()?;
            [signal.router_ip, signal.peer_ip, signal.src_ip]
                .into_iter()
                .flatten()
                .find_map(|ip| snap.value.device_by_confirmed_ip_str(partition, ip))
        })
        .or(signal.fallback_uid);
    serde_json::to_writer(&mut *buf, &Device { uid }).expect("device serialization");
    std::str::from_utf8(buf)
        .expect("serialized JSON is UTF-8")
        .split_at(split)
}
