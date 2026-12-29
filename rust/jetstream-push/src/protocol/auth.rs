// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! NATS `CONNECT` encoder and Ed25519 NKey nonce signing.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::BytesMut;
use ed25519_dalek::{Signer, SigningKey};

use super::{ProtocolError, json::write_json_escaped};
use crate::client::AuthConfig;

/// Encodes a NATS `CONNECT {...}\r\n` command into `buf`.
pub fn write_connect(
    buf: &mut BytesMut,
    auth: &AuthConfig,
    nonce: Option<&str>,
) -> Result<(), ProtocolError> {
    buf.extend_from_slice(
        br#"CONNECT {"verbose":false,"pedantic":false,"tls_required":false,"headers":true,"no_responders":true,"no_echo":true,"protocol":1,"lang":"rust","version":"0.1.0""#,
    );
    match auth {
        AuthConfig::None => {}
        AuthConfig::UserPass { user, pass } => {
            write_kv(buf, b"user", user);
            write_kv(buf, b"pass", pass);
        }
        AuthConfig::Token(token) => {
            write_kv(buf, b"auth_token", token);
        }
        AuthConfig::Creds { jwt, seed } => {
            let nonce = nonce.ok_or(ProtocolError::MissingNonce)?;
            let sig_b64 = sign_nonce(seed, nonce)?;
            write_kv(buf, b"jwt", jwt);
            let sig_str = std::str::from_utf8(&sig_b64).map_err(|_| ProtocolError::InvalidCreds)?;
            write_kv(buf, b"sig", sig_str);
        }
    }
    buf.extend_from_slice(b"}\r\n");
    Ok(())
}

fn write_kv(buf: &mut BytesMut, key: &[u8], value: &str) {
    buf.extend_from_slice(b",\"");
    buf.extend_from_slice(key);
    buf.extend_from_slice(b"\":\"");
    write_json_escaped(buf, value);
    buf.extend_from_slice(b"\"");
}

fn sign_nonce(seed: &str, nonce: &str) -> Result<[u8; 86], ProtocolError> {
    let mut decoded = [0u8; 36];
    let len = decode_base32_nopad(seed.trim(), &mut decoded)?;
    if len != 36 {
        return Err(ProtocolError::InvalidCreds);
    }
    // NATS user seed prefix: 'S' (18 << 3 = 0x90) | 'U' (20 << 3 = 0xA0) -> [0x95, 0x00].
    if decoded[0] != 0x95 || decoded[1] != 0x00 {
        return Err(ProtocolError::InvalidCreds);
    }
    let expected_crc = u16::from_le_bytes([decoded[34], decoded[35]]);
    if crc16_xmodem(&decoded[..34]) != expected_crc {
        return Err(ProtocolError::InvalidCreds);
    }
    let mut raw_key = [0u8; 32];
    raw_key.copy_from_slice(&decoded[2..34]);
    let signing_key = SigningKey::from_bytes(&raw_key);
    raw_key.fill(0);
    decoded.fill(0);
    let sig = signing_key.sign(nonce.as_bytes());
    let mut out = [0u8; 86];
    let n = URL_SAFE_NO_PAD
        .encode_slice(sig.to_bytes(), &mut out)
        .map_err(|_| ProtocolError::InvalidCreds)?;
    if n != 86 {
        return Err(ProtocolError::InvalidCreds);
    }
    Ok(out)
}

fn decode_base32_nopad(input: &str, out: &mut [u8]) -> Result<usize, ProtocolError> {
    let mut buf = 0u16;
    let mut bits = 0u8;
    let mut written = 0usize;
    for b in input.bytes() {
        if b == b'=' {
            continue;
        }
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'2'..=b'7' => b - b'2' + 26,
            _ => return Err(ProtocolError::InvalidCreds),
        };
        buf = (buf << 5) | u16::from(val);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            if written >= out.len() {
                return Err(ProtocolError::InvalidCreds);
            }
            out[written] = (buf >> bits) as u8;
            written += 1;
        }
    }
    Ok(written)
}

fn crc16_xmodem(data: &[u8]) -> u16 {
    let mut crc = 0u16;
    for &b in data {
        crc ^= u16::from(b) << 8;
        for _ in 0..8 {
            if crc & 0x8000 != 0 {
                crc = (crc << 1) ^ 0x1021;
            } else {
                crc <<= 1;
            }
        }
    }
    crc
}

#[cfg(test)]
mod tests {
    use super::{crc16_xmodem, write_connect};
    use crate::{client::AuthConfig, protocol::ProtocolError};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use bytes::BytesMut;
    use ed25519_dalek::{Signature, SigningKey, Verifier};

    fn encode_base32(bytes: &[u8]) -> String {
        const ALPH: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
        let mut out = String::new();
        let mut buf = 0u16;
        let mut bits = 0u8;
        for &b in bytes {
            buf = (buf << 8) | u16::from(b);
            bits += 8;
            while bits >= 5 {
                bits -= 5;
                out.push(ALPH[((buf >> bits) & 0x1f) as usize] as char);
            }
        }
        if bits > 0 {
            out.push(ALPH[((buf << (5 - bits)) & 0x1f) as usize] as char);
        }
        out
    }

    fn synthetic_user_seed(key_bytes: [u8; 32]) -> String {
        let mut raw = [0u8; 36];
        raw[0] = 0x95;
        raw[1] = 0x00;
        raw[2..34].copy_from_slice(&key_bytes);
        let crc = crc16_xmodem(&raw[..34]).to_le_bytes();
        raw[34..36].copy_from_slice(&crc);
        encode_base32(&raw)
    }

    #[test]
    fn creds_connect_signs_nonce_and_rejects_bad_seed_or_missing_nonce() {
        let key_bytes = [7u8; 32];
        let seed = synthetic_user_seed(key_bytes);
        let nonce = "synthetic-nonce-123";
        let auth = AuthConfig::Creds {
            jwt: "synthetic.jwt.token".into(),
            seed: seed.clone(),
        };
        let mut buf = BytesMut::new();
        assert_eq!(
            write_connect(&mut buf, &auth, None),
            Err(ProtocolError::MissingNonce)
        );
        write_connect(&mut buf, &auth, Some(nonce)).unwrap();
        let line = std::str::from_utf8(&buf).unwrap();
        let sig_start = line.find("\"sig\":\"").unwrap() + 7;
        let sig_end = line[sig_start..].find('"').unwrap() + sig_start;
        let sig_bytes = URL_SAFE_NO_PAD.decode(&line[sig_start..sig_end]).unwrap();
        let sig = Signature::from_slice(&sig_bytes).unwrap();
        let verifying_key = SigningKey::from_bytes(&key_bytes).verifying_key();
        verifying_key.verify(nonce.as_bytes(), &sig).unwrap();

        let mut bad_raw = [0u8; 36];
        bad_raw[0] = 0x95;
        bad_raw[2..34].copy_from_slice(&key_bytes);
        let bad_seed = encode_base32(&bad_raw);
        let mut bad_buf = BytesMut::new();
        assert_eq!(
            write_connect(
                &mut bad_buf,
                &AuthConfig::Creds {
                    jwt: "j".into(),
                    seed: bad_seed,
                },
                Some(nonce)
            ),
            Err(ProtocolError::InvalidCreds)
        );
    }
}
