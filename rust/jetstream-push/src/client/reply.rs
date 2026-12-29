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
                && ack.domain.map(str::as_bytes) != Some(exp_dom)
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
            description: err.description.to_owned(),
        }),
        Err(_) => Err(PublishError::UnexpectedAck),
    }
}
