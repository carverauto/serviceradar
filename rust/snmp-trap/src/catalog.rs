//! Two-layer MIB catalog lookup: operator layer checked before shipped catalog.
//!
//! Both layers are immutable [`Catalog`] values behind [`Arc`], so a reload can
//! build and validate a replacement off the hot path and swap the pointer cleanly
//! between batches.

use sha2::{Digest, Sha256};
use snmp_mib::{Catalog, Entry};
use std::sync::Arc;

/// Computes the lowercase hexadecimal SHA-256 digest of `bytes`.
pub fn catalog_digest_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// Immutable snapshot of the shipped and operator MIB catalogs plus their digests.
#[derive(Clone, Debug, Default)]
pub struct LayeredCatalog {
    shipped: Option<Arc<Catalog>>,
    shipped_digest: Option<String>,
    operator: Option<Arc<Catalog>>,
    operator_digest: Option<String>,
}

impl LayeredCatalog {
    /// An empty catalog pair that leaves every OID unresolved.
    pub fn empty() -> Self {
        Self::default()
    }

    /// Creates a layered catalog from optional shipped and operator catalogs.
    /// Digests are computed from the validated buffer bytes when present.
    pub fn new(shipped: Option<Arc<Catalog>>, operator: Option<Arc<Catalog>>) -> Self {
        let shipped_digest = shipped.as_deref().map(|c| catalog_digest_hex(c.as_bytes()));
        let operator_digest = operator
            .as_deref()
            .map(|c| catalog_digest_hex(c.as_bytes()));
        Self {
            shipped,
            shipped_digest,
            operator,
            operator_digest,
        }
    }

    /// Creates a layered catalog with precomputed digests (for callers that
    /// already verified the SHA-256 while loading or downloading).
    pub fn with_digests(
        shipped: Option<(Arc<Catalog>, String)>,
        operator: Option<(Arc<Catalog>, String)>,
    ) -> Self {
        let (shipped, shipped_digest) = match shipped {
            Some((catalog, digest)) => (Some(catalog), Some(digest)),
            None => (None, None),
        };
        let (operator, operator_digest) = match operator {
            Some((catalog, digest)) => (Some(catalog), Some(digest)),
            None => (None, None),
        };
        Self {
            shipped,
            shipped_digest,
            operator,
            operator_digest,
        }
    }

    /// Returns a new layered catalog with the shipped layer replaced.
    pub fn with_shipped(&self, catalog: Arc<Catalog>, digest: impl Into<String>) -> Self {
        Self {
            shipped: Some(catalog),
            shipped_digest: Some(digest.into()),
            operator: self.operator.clone(),
            operator_digest: self.operator_digest.clone(),
        }
    }

    /// Returns a new layered catalog with the operator layer replaced (or cleared).
    pub fn with_operator(&self, operator: Option<(Arc<Catalog>, String)>) -> Self {
        let (operator, operator_digest) = match operator {
            Some((catalog, digest)) => (Some(catalog), Some(digest)),
            None => (None, None),
        };
        Self {
            shipped: self.shipped.clone(),
            shipped_digest: self.shipped_digest.clone(),
            operator,
            operator_digest,
        }
    }

    /// Exact OID lookup, preferring the operator layer over the shipped catalog.
    pub fn get(&self, oid: &[u32]) -> Option<Entry<'_>> {
        self.operator
            .as_deref()
            .and_then(|c| c.get(oid))
            .or_else(|| self.shipped.as_deref().and_then(|c| c.get(oid)))
    }

    /// Longest-prefix OID lookup across both layers.
    ///
    /// Returns the more specific match (shorter remaining instance slice). Ties
    /// break in favor of the operator layer, so an operator definition always
    /// overrides the shipped entry for the same OID.
    pub fn longest_prefix<'o>(&self, oid: &'o [u32]) -> Option<(Entry<'_>, &'o [u32])> {
        let op = self.operator.as_deref().and_then(|c| c.longest_prefix(oid));
        let sh = self.shipped.as_deref().and_then(|c| c.longest_prefix(oid));
        match (op, sh) {
            (Some((op_entry, op_rest)), Some((sh_entry, sh_rest))) => {
                if op_rest.len() <= sh_rest.len() {
                    Some((op_entry, op_rest))
                } else {
                    Some((sh_entry, sh_rest))
                }
            }
            (Some(found), None) | (None, Some(found)) => Some(found),
            (None, None) => None,
        }
    }

    pub fn shipped_digest(&self) -> Option<&str> {
        self.shipped_digest.as_deref()
    }

    pub fn operator_digest(&self) -> Option<&str> {
        self.operator_digest.as_deref()
    }

    pub fn shipped(&self) -> Option<&Arc<Catalog>> {
        self.shipped.as_ref()
    }

    pub fn operator(&self) -> Option<&Arc<Catalog>> {
        self.operator.as_ref()
    }

    pub fn is_empty(&self) -> bool {
        self.shipped.is_none() && self.operator.is_none()
    }
}
