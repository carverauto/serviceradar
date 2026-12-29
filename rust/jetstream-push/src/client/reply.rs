// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Reply-inbox token matching and borrowed `PubAck` validation.

use super::{ConfirmedAck, PublishError};
use crate::{
    protocol::{self, PubAckResponse, parse_u64_hex_trimmed},
    slots::SlotTable,
};

pub(super) fn resolve_reply(
    slots: &mut SlotTable,
    prefix: &[u8],
    subject: &[u8],
    status: Option<u16>,
    payload: &[u8],
) {
    let Some(token_hex) = subject.strip_prefix(prefix) else {
        return;
    };
    let Some(token) = parse_u64_hex_trimmed(token_hex) else {
        return;
    };
    let generation = slots.generation();
    let Some((expected_stream, expected_domain)) = slots.expected(token, generation) else {
        return;
    };
    let result = match status {
        Some(503) => Err(PublishError::NoResponders),
        Some(code) if code >= 400 => Err(PublishError::BrokerError {
            code,
            err_code: 0,
            description: format!("NATS status {code}"),
        }),
        _ => eval_pub_ack(payload, expected_stream, expected_domain),
    };
    slots.resolve(token, generation, result);
}

fn eval_pub_ack(
    payload: &[u8],
    expected_stream: &[u8],
    expected_domain: Option<&[u8]>,
) -> Result<ConfirmedAck, PublishError> {
    match protocol::parse_pub_ack(payload) {
        Ok(PubAckResponse::Ack(ack)) => {
            if ack.stream.as_bytes() != expected_stream {
                return Err(PublishError::UnexpectedAck);
            }
            if let Some(exp_dom) = expected_domain
                && ack.domain.as_deref().map(str::as_bytes) != Some(exp_dom)
            {
                return Err(PublishError::UnexpectedAck);
            }
            Ok(ConfirmedAck {
                sequence: ack.seq,
                duplicate: ack.duplicate,
            })
        }
        Ok(PubAckResponse::Error(err)) => Err(PublishError::BrokerError {
            code: err.code,
            err_code: err.err_code,
            description: err.description.into_owned(),
        }),
        Err(_) => Err(PublishError::UnexpectedAck),
    }
}

#[cfg(test)]
mod tests {
    use super::eval_pub_ack;
    use crate::client::{ConfirmedAck, PublishError};

    #[test]
    fn eval_pub_ack_matches_json_escaped_stream_domain_and_error() {
        let ack = eval_pub_ack(
            br#"{"\u0073tream":"a\u0026b","domain":"hub\u002d1","\u0073eq":7}"#,
            b"a&b",
            Some(b"hub-1"),
        )
        .unwrap();
        assert_eq!(
            ack,
            ConfirmedAck {
                sequence: 7,
                duplicate: false
            }
        );

        let err = eval_pub_ack(
            br#"{"\u0065rror":{"code":400,"err_code":10060,"description":"bad\nstream \"x\""}}"#,
            b"a&b",
            None,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            PublishError::BrokerError {
                code: 400,
                err_code: 10060,
                description,
            } if description == "bad\nstream \"x\""
        ));
    }
}
