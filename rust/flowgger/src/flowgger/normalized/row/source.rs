use super::{Json, Value, field};
use std::net::IpAddr;

/// The sender address, from the first of `source_ip`, `_remote_addr` and
/// `source` that holds one. Each may carry a partition prefix, a port or
/// IPv6 brackets around the address. When `_remote_addr` still matches the
/// transport `(partition, peer)`, parse `peer` directly so a hex partition
/// prefix cannot be mistaken for an IPv6 hextet.
pub(super) fn source_ip(record: &Json, transport_addr: Option<(&str, &str)>) -> Option<String> {
    if let Some(ip) = field(record, "source_ip", "sourceIp")
        .and_then(Value::as_str)
        .and_then(address)
    {
        return Some(ip.to_owned());
    }
    if let Some(remote) = record.get("_remote_addr").and_then(Value::as_str) {
        let candidate = match transport_addr {
            Some((partition, peer))
                if remote
                    .strip_prefix(partition)
                    .and_then(|rest| rest.strip_prefix(':'))
                    == Some(peer) =>
            {
                peer
            }
            _ => remote,
        };
        if let Some(ip) = address(candidate) {
            return Some(ip.to_owned());
        }
    }
    record
        .get("source")
        .and_then(Value::as_str)
        .and_then(address)
        .map(str::to_owned)
}

pub(super) fn address(value: &str) -> Option<&str> {
    let value = value.trim();
    for candidate in [value, bracketless(value)] {
        if candidate.parse::<IpAddr>().is_ok() {
            return Some(candidate);
        }
        if let Some((prefix, rest)) = candidate.split_once(':')
            && let Some(ip) = [prefix, rest, bracketless(rest)]
                .into_iter()
                .find(|ip| ip.parse::<IpAddr>().is_ok())
        {
            return Some(ip);
        }
    }
    None
}

fn bracketless(value: &str) -> &str {
    let Some((address, tail)) = value
        .strip_prefix('[')
        .and_then(|rest| rest.split_once(']'))
    else {
        return value;
    };
    let port = tail.strip_prefix(':');
    let tail_is_port = tail.is_empty()
        || port.is_some_and(|port| !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()));
    if !address.is_empty() && tail_is_port {
        address
    } else {
        value
    }
}
