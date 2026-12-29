// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! NATS `CONNECT` encoder and Ed25519 NKey nonce signing.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::BytesMut;
use ed25519_dalek::{Signer, SigningKey};

use super::{ProtocolError, json::write_json_escaped};
use crate::client::AuthConfig;

/// Appends one NATS `CONNECT {...}\r\n` command to `buf`.
/// On error the buffer is unchanged and can be reused for a retry.
pub fn write_connect(
    buf: &mut BytesMut,
    auth: &AuthConfig,
    nonce: Option<&str>,
) -> Result<(), ProtocolError> {
    let sig_b64;
    let creds = match auth {
        AuthConfig::None => None,
        AuthConfig::Creds { jwt, seed } => {
            let nonce = nonce.ok_or(ProtocolError::MissingNonce)?;
            sig_b64 = sign_nonce(seed, nonce)?;
            let sig_str = std::str::from_utf8(&sig_b64).map_err(|_| ProtocolError::InvalidCreds)?;
            Some((jwt.as_str(), sig_str))
        }
    };
    buf.extend_from_slice(
        br#"CONNECT {"verbose":false,"pedantic":false,"tls_required":false,"headers":true,"no_responders":true,"protocol":1,"lang":"rust","version":"0.1.0""#,
    );
    if let Some((jwt, sig_str)) = creds {
        write_kv(buf, b"jwt", jwt);
        write_kv(buf, b"sig", sig_str);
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
    let seed = seed.trim();
    if seed.len() != 58 {
        return Err(ProtocolError::InvalidCreds);
    }
    let mut decoded = [0u8; 36];
    let len = decode_base32_nopad(seed, &mut decoded)?;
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
    if bits >= 5 || (bits > 0 && (buf & ((1u16 << bits) - 1)) != 0) {
        return Err(ProtocolError::InvalidCreds);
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
    use super::write_connect;
    use crate::{client::AuthConfig, protocol::ProtocolError};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use bytes::BytesMut;
    use ed25519_dalek::{Signature, Verifier, VerifyingKey};

    // Synthetic NKey user seed wrapping the RFC 8032 §7.1 Test Vector 1 private key
    // with an independently computed CRC16-XMODEM checksum (0x100b).
    const RFC8032_TEST1_USER_SEED: &str =
        "SUAJ2YNRTXX72WTAXKCEV5ES5QWMIRCJYVUXWMTJDFYDXLADDSXH6YALCA";
    const RFC8032_TEST1_BAD_CRC_SEED: &str =
        "SUAJ2YNRTXX72WTAXKCEV5ES5QWMIRCJYVUXWMTJDFYDXLADDSXH6YAKCA";
    const RFC8032_TEST1_PUBLIC_KEY: [u8; 32] = [
        0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07,
        0x3a, 0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07,
        0x51, 0x1a,
    ];

    #[test]
    fn creds_connect_signs_nonce_and_rejects_bad_seed_or_missing_nonce() {
        let nonce = "synthetic-nonce-123";
        let auth = AuthConfig::Creds {
            jwt: "synthetic.jwt.token".into(),
            seed: RFC8032_TEST1_USER_SEED.into(),
        };
        let mut buf = BytesMut::new();
        assert_eq!(
            write_connect(&mut buf, &auth, None),
            Err(ProtocolError::MissingNonce)
        );
        assert!(buf.is_empty());
        assert_eq!(
            write_connect(
                &mut buf,
                &AuthConfig::Creds {
                    jwt: "j".into(),
                    seed: RFC8032_TEST1_BAD_CRC_SEED.into(),
                },
                Some(nonce)
            ),
            Err(ProtocolError::InvalidCreds)
        );
        assert!(buf.is_empty());
        write_connect(&mut buf, &auth, Some(nonce)).unwrap();
        let line = std::str::from_utf8(&buf).unwrap();
        let json_str = line
            .strip_prefix("CONNECT ")
            .and_then(|s| s.strip_suffix("\r\n"))
            .expect("single CONNECT command");
        let parsed: serde_json::Value = serde_json::from_str(json_str).unwrap();
        assert_eq!(parsed["jwt"], "synthetic.jwt.token");
        assert_eq!(parsed["headers"], true);
        assert_eq!(parsed["no_responders"], true);
        assert!(parsed.get("no_echo").is_none());
        let sig_b64 = parsed["sig"].as_str().unwrap();
        let sig_bytes = URL_SAFE_NO_PAD.decode(sig_b64).unwrap();
        let sig = Signature::from_slice(&sig_bytes).unwrap();
        let verifying_key = VerifyingKey::from_bytes(&RFC8032_TEST1_PUBLIC_KEY).unwrap();
        verifying_key.verify(nonce.as_bytes(), &sig).unwrap();

        let invalid_seeds = [
            RFC8032_TEST1_BAD_CRC_SEED.to_owned(),
            format!("{RFC8032_TEST1_USER_SEED}======"),
            format!(
                "{}={}",
                &RFC8032_TEST1_USER_SEED[..10],
                &RFC8032_TEST1_USER_SEED[10..]
            ),
            format!("{}B", &RFC8032_TEST1_USER_SEED[..57]),
            format!("{RFC8032_TEST1_USER_SEED}A"),
        ];
        for bad_seed in invalid_seeds {
            let mut bad_buf = BytesMut::from("KEEP");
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
            assert_eq!(&bad_buf[..], b"KEEP");
        }
    }
}
