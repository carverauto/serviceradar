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
use thiserror::Error;
use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::grpc_frame::GrpcAuthMetadata;

pub const CREDENTIAL_REDEEM_SUBJECT: &str = "serviceradar.control.gnmi.credentials.redeem";
pub const CREDENTIAL_REDEEM_SCHEMA_V1: &str = "serviceradar.gnmi.credential_redemption.v1";

const EXPIRY_CONSISTENCY_SKEW_MS: u64 = 1_000;
const TTL_EXPIRY_DRIFT_MS: u64 = 5_000;

#[derive(Debug, Error)]
pub enum RedeemError {
    #[error("credential redemption denied: {0}")]
    Denied(String),
    #[error("credential redemption transport error: {0}")]
    Transport(String),
}

impl RedeemError {
    #[inline]
    pub fn is_denied(&self) -> bool {
        matches!(self, Self::Denied(_))
    }
}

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
    #[serde(default)]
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
        self.revoked
            || self.ok != Some(true)
            || self.error.as_deref().is_some_and(|e| !e.trim().is_empty())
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
            &self.tls_server_name,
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
        match self.verify_tls {
            Some(v) => hasher.update([1u8, u8::from(v)]),
            None => hasher.update([0u8, 0u8]),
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
            (Some(c), Some(k)) if !c.trim().is_empty() && !k.trim().is_empty() => {
                Some((c.as_bytes().to_vec(), k.as_bytes().to_vec()))
            }
            _ => None,
        }
    }

    pub fn has_usable_auth(&self) -> bool {
        let has_user = self
            .username
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());
        let has_pass = self
            .password
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());
        let has_token = self.token.as_deref().is_some_and(|s| !s.trim().is_empty());
        let has_cert = self
            .client_cert_pem
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());
        let has_key = self
            .client_key_pem
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());

        if self.client_cert_pem.is_some() != self.client_key_pem.is_some() {
            return false;
        }
        if has_cert != has_key {
            return false;
        }
        if self.username.is_some() && !has_user {
            return false;
        }
        if self.password.is_some() && !has_pass {
            return false;
        }
        if self.token.is_some() && !has_token {
            return false;
        }
        (has_user && has_pass) || has_token || (has_cert && has_key)
    }

    pub fn resolve_ttl(&self, now_unix_ms: u64) -> Result<Duration> {
        ensure!(
            !self.is_denied_or_revoked(),
            "credential grant denied or revoked"
        );

        let mut abs_unix_ms: Option<u64> = None;
        if self.expires_at_unix_ms > 0 {
            abs_unix_ms = Some(self.expires_at_unix_ms);
        }
        if let Some(rfc3339) = self.expires_at.as_deref() {
            ensure!(!rfc3339.trim().is_empty(), "empty expires_at timestamp");
            let dt = chrono::DateTime::parse_from_rfc3339(rfc3339)
                .with_context(|| format!("invalid expires_at RFC3339 '{rfc3339}'"))?;
            let parsed_ms = u64::try_from(dt.timestamp_millis())
                .map_err(|_| anyhow::anyhow!("negative expires_at timestamp"))?;
            if let Some(prev_ms) = abs_unix_ms {
                ensure!(
                    prev_ms.abs_diff(parsed_ms) <= EXPIRY_CONSISTENCY_SKEW_MS,
                    "inconsistent expires_at and expires_at_unix_ms"
                );
                abs_unix_ms = Some(prev_ms.min(parsed_ms));
            } else {
                abs_unix_ms = Some(parsed_ms);
            }
        }

        let abs_remaining_ms = match abs_unix_ms {
            Some(exp_ms) => {
                let rem = exp_ms.saturating_sub(now_unix_ms);
                ensure!(rem > 0, "redeemed credential absolute expiry has passed");
                Some(rem)
            }
            None => None,
        };

        let ttl_ms = match (self.ttl_ms, abs_remaining_ms) {
            (Some(ttl), Some(abs_rem)) => {
                ensure!(ttl > 0, "redeemed credential has expired TTL");
                ensure!(
                    ttl <= abs_rem.saturating_add(TTL_EXPIRY_DRIFT_MS),
                    "redeemed credential ttl_ms exceeds absolute expiry"
                );
                ttl.min(abs_rem)
            }
            (Some(ttl), None) => {
                ensure!(ttl > 0, "redeemed credential has expired TTL");
                ttl
            }
            (None, Some(abs_rem)) => abs_rem,
            (None, None) => anyhow::bail!("redeemed credential missing expiry"),
        };

        Ok(Duration::from_millis(ttl_ms))
    }

    pub fn validate_for_request(
        &self,
        req: &RedeemCredentialRequest<'_>,
        now_unix_ms: u64,
    ) -> std::result::Result<Duration, RedeemError> {
        if self.revoked {
            return Err(RedeemError::Denied("credential grant revoked".into()));
        }
        if self.ok != Some(true) {
            let reason = self
                .error
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("redemption response not ok");
            return Err(RedeemError::Denied(reason.to_owned()));
        }
        if let Some(err) = self.error.as_deref().filter(|s| !s.trim().is_empty()) {
            return Err(RedeemError::Denied(err.to_owned()));
        }
        if self.schema.as_deref() != Some(CREDENTIAL_REDEEM_SCHEMA_V1) {
            return Err(RedeemError::Denied(
                "unexpected credential redemption schema".into(),
            ));
        }
        if self.grant_id.as_deref() != Some(req.grant_id) {
            return Err(RedeemError::Denied(
                "redeemed grant_id does not match request".into(),
            ));
        }
        if self.device_uid.as_deref() != Some(req.device_uid) {
            return Err(RedeemError::Denied(
                "redeemed device_uid does not match request".into(),
            ));
        }
        if self.endpoint.as_deref() != Some(req.endpoint) {
            return Err(RedeemError::Denied(
                "redeemed endpoint does not match request".into(),
            ));
        }
        if self.verify_tls == Some(false) {
            return Err(RedeemError::Denied(
                "redeemed credential disables TLS verification".into(),
            ));
        }
        if !self.has_usable_auth() {
            return Err(RedeemError::Denied(
                "redeemed credential lacks usable authentication material".into(),
            ));
        }
        self.resolve_ttl(now_unix_ms)
            .map_err(|err| RedeemError::Denied(err.to_string()))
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
        let ttl = cred.resolve_ttl(now_unix_ms())?;
        Ok(Self::from_validated(grant_id, cred, now, ttl))
    }

    pub(crate) fn from_validated(
        grant_id: String,
        cred: RedeemedCredential,
        now: Instant,
        ttl: Duration,
    ) -> Self {
        let fingerprint = cred.fingerprint();
        Self {
            grant_id,
            cred,
            issued_at: now,
            renew_at: now + ttl / 2,
            expires_at: now + ttl,
            fingerprint,
        }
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
    req: &RedeemCredentialRequest<'_>,
    timeout_dur: Duration,
) -> std::result::Result<(RedeemedCredential, Duration), RedeemError> {
    let payload = serde_json::to_vec(req).map_err(|err| {
        RedeemError::Transport(format!("encode credential redeem request: {err}"))
    })?;
    let resp = tokio::time::timeout(
        timeout_dur,
        client.request(CREDENTIAL_REDEEM_SUBJECT.to_owned(), payload.into()),
    )
    .await
    .map_err(|_| RedeemError::Transport("credential redeem request timed out".into()))?
    .map_err(|err| {
        RedeemError::Transport(format!("credential redeem NATS request failed: {err}"))
    })?;
    let cred: RedeemedCredential = serde_json::from_slice(&resp.payload).map_err(|err| {
        RedeemError::Denied(format!("decode redeemed credential response: {err}"))
    })?;
    let ttl = cred.validate_for_request(req, now_unix_ms())?;
    Ok((cred, ttl))
}

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_millis() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_cred() -> RedeemedCredential {
        RedeemedCredential {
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
        }
    }

    #[test]
    fn credential_lease_renews_at_half_ttl_and_redacts_debug() {
        let cred = sample_cred();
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

        let future = (chrono::Utc::now() + chrono::TimeDelta::seconds(60)).to_rfc3339();
        let mut rfc_cred = sample_cred();
        rfc_cred.grant_id = Some("grant-2".into());
        rfc_cred.expires_at = Some(future);
        rfc_cred.ttl_ms = None;
        let ttl = rfc_cred.resolve_ttl(now_unix_ms()).unwrap();
        assert!(ttl >= Duration::from_secs(50) && ttl <= Duration::from_secs(61));
    }

    #[test]
    fn validates_binding_auth_material_expiry_consistency_and_sni_fingerprint() {
        let req = RedeemCredentialRequest {
            component_id: "collector-1",
            grant_id: "grant-1",
            device_uid: "sr:synthetic-router-01",
            endpoint: "192.0.2.10:6030",
            pool_id: "pool-a",
        };
        let base = sample_cred();
        let now_ms = now_unix_ms();
        assert!(base.validate_for_request(&req, now_ms).is_ok());

        let mut sni_changed = base.clone();
        sni_changed.tls_server_name = Some("router-b.example.test".into());
        assert_ne!(base.fingerprint(), sni_changed.fingerprint());

        let mut missing_ok = base.clone();
        missing_ok.ok = None;
        assert!(missing_ok.validate_for_request(&req, now_ms).is_err());

        let mut wrong_schema = base.clone();
        wrong_schema.schema = Some("wrong.v1".into());
        assert!(wrong_schema.validate_for_request(&req, now_ms).is_err());

        let mut wrong_grant = base.clone();
        wrong_grant.grant_id = Some("other-grant".into());
        assert!(wrong_grant.validate_for_request(&req, now_ms).is_err());

        let mut wrong_device = base.clone();
        wrong_device.device_uid = Some("other-device".into());
        assert!(wrong_device.validate_for_request(&req, now_ms).is_err());

        let mut wrong_endpoint = base.clone();
        wrong_endpoint.endpoint = Some("192.0.2.99:6030".into());
        assert!(wrong_endpoint.validate_for_request(&req, now_ms).is_err());

        let mut no_auth = base.clone();
        no_auth.username = None;
        no_auth.password = None;
        no_auth.token = None;
        no_auth.client_cert_pem = None;
        no_auth.client_key_pem = None;
        assert!(no_auth.validate_for_request(&req, now_ms).is_err());

        let mut expired_abs_with_ttl = base.clone();
        expired_abs_with_ttl.expires_at_unix_ms = now_ms.saturating_sub(1_000);
        expired_abs_with_ttl.ttl_ms = Some(60_000);
        assert!(
            expired_abs_with_ttl
                .validate_for_request(&req, now_ms)
                .is_err()
        );
    }
}
