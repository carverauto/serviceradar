// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Memory-only credential redemption (`serviceradar.control.gnmi.credentials.redeem`)
//! with zeroize-on-drop and proactive renewal at <= 50% remaining TTL.

use std::{
    fmt,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::grpc_frame::GrpcAuthMetadata;

pub const CREDENTIAL_REDEEM_SUBJECT: &str = "serviceradar.control.gnmi.credentials.redeem";
pub const CREDENTIAL_REDEEM_SCHEMA_V1: &str = "serviceradar.gnmi.credential_redemption.v1";

#[derive(Serialize)]
pub struct RedeemCredentialRequest<'a> {
    pub component_id: &'a str,
    pub grant_id: &'a str,
    pub device_uid: &'a str,
    pub endpoint: &'a str,
    pub pool_id: &'a str,
}

#[derive(Clone, Deserialize, Serialize, Zeroize, ZeroizeOnDrop)]
pub struct RedeemedCredential {
    #[zeroize(skip)]
    #[serde(default)]
    pub ok: Option<bool>,
    #[zeroize(skip)]
    #[serde(default, alias = "schema_version")]
    pub schema: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub grant_id: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub device_uid: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub endpoint: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub expires_at: Option<String>,
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub password: Option<String>,
    #[serde(default)]
    pub token: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub client_cert_ref: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub tls_server_name: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub verify_tls: Option<bool>,
    #[serde(default)]
    pub client_cert_pem: Option<String>,
    #[serde(default)]
    pub client_key_pem: Option<String>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[zeroize(skip)]
    #[serde(default)]
    pub expires_at_unix_ms: u64,
    #[zeroize(skip)]
    #[serde(default)]
    pub ttl_ms: Option<u64>,
    #[zeroize(skip)]
    #[serde(default)]
    pub revoked: bool,
    #[zeroize(skip)]
    #[serde(default)]
    pub error: Option<String>,
}

impl fmt::Debug for RedeemedCredential {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RedeemedCredential")
            .field("ok", &self.ok)
            .field("schema", &self.schema)
            .field("grant_id", &self.grant_id)
            .field("device_uid", &self.device_uid)
            .field("expires_at", &self.expires_at)
            .field("username", &self.username.as_ref().map(|_| "[REDACTED]"))
            .field("password", &self.password.as_ref().map(|_| "[REDACTED]"))
            .field("token", &self.token.as_ref().map(|_| "[REDACTED]"))
            .field("client_cert_ref", &self.client_cert_ref)
            .field("tls_server_name", &self.tls_server_name)
            .field("verify_tls", &self.verify_tls)
            .field(
                "client_cert_pem",
                &self.client_cert_pem.as_ref().map(|_| "[REDACTED]"),
            )
            .field(
                "client_key_pem",
                &self.client_key_pem.as_ref().map(|_| "[REDACTED]"),
            )
            .field("has_ca_pem", &self.ca_pem.is_some())
            .field("expires_at_unix_ms", &self.expires_at_unix_ms)
            .field("ttl_ms", &self.ttl_ms)
            .field("revoked", &self.revoked)
            .finish()
    }
}

impl RedeemedCredential {
    pub fn is_denied_or_revoked(&self) -> bool {
        self.revoked || self.ok == Some(false)
    }

    pub fn fingerprint(&self) -> [u8; 32] {
        let mut hasher = Sha256::new();
        for opt in [
            &self.username,
            &self.password,
            &self.token,
            &self.client_cert_pem,
            &self.client_key_pem,
            &self.ca_pem,
        ] {
            match opt {
                Some(s) => {
                    hasher.update([1u8]);
                    hasher.update((s.len() as u64).to_be_bytes());
                    hasher.update(s.as_bytes());
                }
                None => hasher.update([0u8]),
            }
        }
        hasher.finalize().into()
    }

    pub fn grpc_auth(&self) -> Option<GrpcAuthMetadata> {
        if self.username.is_none() && self.password.is_none() && self.token.is_none() {
            return None;
        }
        Some(GrpcAuthMetadata {
            username: self.username.clone(),
            password: self.password.clone(),
            bearer_token: self.token.clone(),
        })
    }

    pub fn client_identity_pem(&self) -> Option<(Vec<u8>, Vec<u8>)> {
        match (&self.client_cert_pem, &self.client_key_pem) {
            (Some(c), Some(k)) => Some((c.as_bytes().to_vec(), k.as_bytes().to_vec())),
            _ => None,
        }
    }

    pub fn resolve_ttl(&self, now_unix_ms: u64) -> Result<Duration> {
        ensure!(!self.is_denied_or_revoked(), "credential grant revoked");
        let ttl_ms = if let Some(ms) = self.ttl_ms {
            ms
        } else if self.expires_at_unix_ms > 0 {
            self.expires_at_unix_ms.saturating_sub(now_unix_ms)
        } else if let Some(rfc3339) = self.expires_at.as_deref() {
            let dt = chrono::DateTime::parse_from_rfc3339(rfc3339)
                .with_context(|| format!("invalid expires_at RFC3339 '{rfc3339}'"))?;
            let exp_ms = u64::try_from(dt.timestamp_millis().max(0)).unwrap_or(0);
            exp_ms.saturating_sub(now_unix_ms)
        } else {
            0
        };
        ensure!(ttl_ms > 0, "redeemed credential has expired TTL");
        Ok(Duration::from_millis(ttl_ms))
    }
}

/// Active in-memory credential lease with proactive renewal at <= 50% remaining TTL.
#[derive(Zeroize, ZeroizeOnDrop)]
pub struct CredentialLease {
    pub grant_id: String,
    pub cred: RedeemedCredential,
    #[zeroize(skip)]
    pub issued_at: Instant,
    #[zeroize(skip)]
    pub renew_at: Instant,
    #[zeroize(skip)]
    pub expires_at: Instant,
    pub fingerprint: [u8; 32],
}

impl fmt::Debug for CredentialLease {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CredentialLease")
            .field("grant_id", &"[REDACTED]")
            .field("cred", &self.cred)
            .field("renew_at", &self.renew_at)
            .field("expires_at", &self.expires_at)
            .finish()
    }
}

impl CredentialLease {
    pub fn from_redeemed(grant_id: String, cred: RedeemedCredential, now: Instant) -> Result<Self> {
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or(Duration::ZERO)
            .as_millis() as u64;
        let ttl = cred.resolve_ttl(now_ms)?;
        let fingerprint = cred.fingerprint();
        Ok(Self {
            grant_id,
            cred,
            issued_at: now,
            renew_at: now + ttl / 2,
            expires_at: now + ttl,
            fingerprint,
        })
    }

    #[inline]
    pub fn needs_renewal(&self, now: Instant) -> bool {
        now >= self.renew_at
    }

    #[inline]
    pub fn is_expired(&self, now: Instant) -> bool {
        self.cred.is_denied_or_revoked() || now >= self.expires_at
    }
}

pub async fn redeem_credential(
    client: &async_nats::Client,
    subject: &str,
    req: &RedeemCredentialRequest<'_>,
    timeout_dur: Duration,
) -> Result<RedeemedCredential> {
    let payload = serde_json::to_vec(req).context("encode credential redeem request")?;
    let resp = tokio::time::timeout(
        timeout_dur,
        client.request(subject.to_owned(), payload.into()),
    )
    .await
    .context("credential redeem request timed out")?
    .context("credential redeem NATS request failed")?;
    let cred: RedeemedCredential =
        serde_json::from_slice(&resp.payload).context("decode redeemed credential response")?;
    ensure!(!cred.is_denied_or_revoked(), "credential grant revoked");
    Ok(cred)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn credential_lease_renews_at_half_ttl_and_redacts_debug() {
        let cred = RedeemedCredential {
            ok: Some(true),
            schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
            grant_id: Some("grant-1".into()),
            device_uid: Some("sr:synthetic-router-01".into()),
            endpoint: Some("192.0.2.10:6030".into()),
            expires_at: None,
            username: Some("netops-svc".into()),
            password: Some("super-secret-gnmi-pass".into()),
            token: Some("secret-bearer-token".into()),
            client_cert_ref: None,
            tls_server_name: None,
            verify_tls: Some(true),
            client_cert_pem: Some("CLIENT-CERT".into()),
            client_key_pem: Some("PRIVATE-KEY".into()),
            ca_pem: None,
            expires_at_unix_ms: 0,
            ttl_ms: Some(10_000),
            revoked: false,
            error: None,
        };
        let dbg = format!("{cred:?}");
        assert!(!dbg.contains("super-secret-gnmi-pass"));
        assert!(!dbg.contains("secret-bearer-token"));
        assert!(!dbg.contains("PRIVATE-KEY"));
        assert!(dbg.contains("[REDACTED]"));

        let t0 = Instant::now();
        let lease = CredentialLease::from_redeemed("grant-1".into(), cred, t0).unwrap();
        let lease_dbg = format!("{lease:?}");
        assert!(!lease_dbg.contains("super-secret-gnmi-pass"));

        assert!(!lease.needs_renewal(t0 + Duration::from_millis(4_999)));
        assert!(lease.needs_renewal(t0 + Duration::from_millis(5_000)));
        assert!(!lease.is_expired(t0 + Duration::from_millis(9_999)));
        assert!(lease.is_expired(t0 + Duration::from_millis(10_000)));

        // Verify RFC3339 expires_at fallback matches Core C1 reply payload.
        let future = (chrono::Utc::now() + chrono::TimeDelta::seconds(60)).to_rfc3339();
        let rfc_cred = RedeemedCredential {
            ok: Some(true),
            schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
            grant_id: Some("grant-2".into()),
            device_uid: Some("sr:synthetic-router-01".into()),
            endpoint: Some("192.0.2.10:6030".into()),
            expires_at: Some(future),
            username: Some("netops-svc".into()),
            password: Some("synthetic-pass".into()),
            token: None,
            client_cert_ref: None,
            tls_server_name: None,
            verify_tls: Some(true),
            client_cert_pem: None,
            client_key_pem: None,
            ca_pem: None,
            expires_at_unix_ms: 0,
            ttl_ms: None,
            revoked: false,
            error: None,
        };
        let ttl = rfc_cred.resolve_ttl(now_unix_ms()).unwrap();
        assert!(ttl >= Duration::from_secs(50) && ttl <= Duration::from_secs(61));
    }

    fn now_unix_ms() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or(Duration::ZERO)
            .as_millis() as u64
    }
}
