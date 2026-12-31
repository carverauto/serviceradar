use super::super::filters::is_valid_jsonb_key;

/// JSONB columns on `ocsf_devices` whose arbitrary sub-keys can be grouped on.
/// These mirror the sub-key filters in `filters/jsonb.rs`.
const JSONB_GROUP_COLUMNS: [&str; 2] = ["tags", "metadata"];

pub(in crate::query::devices) const SUPPORTED_GROUP_FIELDS: &str = "type, vendor_name, risk_level, availability, is_available, is_active, gateway_id, network, availability_changed_at, classification_source, passive_os_family, ja4, hassh, confidence_tier, tags.<key>, metadata.<key>";

#[derive(Debug, Clone, PartialEq)]
pub(in crate::query::devices) enum DeviceGroupField {
    Type,
    VendorName,
    RiskLevel,
    /// Canonical merged availability state.
    Availability,
    IsAvailable,
    IsActive,
    GatewayId,
    /// IPv4 `/24` or IPv6 `/64` prefix derived from the device's first valid IP.
    Network,
    /// 5-minute UTC bucket derived from naive UTC `availability_changed_at`.
    AvailabilityChangedAt,
    ClassificationSource,
    PassiveOsFamily,
    Ja4,
    Hassh,
    ConfidenceTier,
    /// A sub-key of a JSONB column, e.g. `tags.gate`. `key` is always validated
    /// by `is_valid_jsonb_key` before construction because it is interpolated
    /// into SQL rather than bound as a parameter.
    Jsonb {
        column: &'static str,
        key: String,
    },
}

impl DeviceGroupField {
    pub(super) fn from_str(s: &str) -> Option<Self> {
        match s.to_lowercase().as_str() {
            "type" | "device_type" => return Some(Self::Type),
            "vendor_name" | "vendor" => return Some(Self::VendorName),
            "risk_level" | "risk" => return Some(Self::RiskLevel),
            "availability" => return Some(Self::Availability),
            "is_available" | "available" => return Some(Self::IsAvailable),
            "is_active" | "active" => return Some(Self::IsActive),
            "gateway_id" | "gateway" => return Some(Self::GatewayId),
            "network" => return Some(Self::Network),
            "availability_changed_at" | "availability_changed_at_5m" => {
                return Some(Self::AvailabilityChangedAt);
            }
            "classification_source" => return Some(Self::ClassificationSource),
            "passive_os_family" => return Some(Self::PassiveOsFamily),
            "ja4" => return Some(Self::Ja4),
            "hassh" => return Some(Self::Hassh),
            "confidence_tier" => return Some(Self::ConfidenceTier),
            _ => {}
        }

        // `tags.<key>` / `metadata.<key>`. Only the first `.` separates the
        // column from the key; `is_valid_jsonb_key` rejects any remaining dot,
        // so nested paths are refused rather than silently truncated.
        //
        // Only the column name is case-folded. JSONB keys are case-sensitive in
        // Postgres and tag ingestion preserves whatever casing the operator
        // used, so lowercasing `tags.Gate` here would read `tags->>'gate'` and
        // bucket every real "Gate" row under 'Unknown'.
        let (column, key) = s.split_once('.')?;
        let column_lowered = column.to_lowercase();
        let column = JSONB_GROUP_COLUMNS
            .iter()
            .find(|candidate| **candidate == column_lowered)?;

        if !is_valid_jsonb_key(key) {
            return None;
        }

        Some(Self::Jsonb {
            column,
            key: key.to_string(),
        })
    }

    pub(super) fn column(&self) -> String {
        match self {
            Self::Type => "COALESCE(NULLIF(trim(type), ''), 'Unknown')".to_string(),
            Self::VendorName => "COALESCE(NULLIF(trim(vendor_name), ''), 'Unknown')".to_string(),
            Self::RiskLevel => "COALESCE(risk_level, 'Unknown')".to_string(),
            Self::Availability => "availability_state".to_string(),
            Self::IsAvailable => "COALESCE(is_available, false)".to_string(),
            Self::IsActive => "COALESCE(is_active, true)".to_string(),
            Self::GatewayId => "gateway_id".to_string(),
            Self::Network => {
                let ip = super::super::filters::safe_device_ip_inet_sql();
                format!(
                    "COALESCE(CASE WHEN {ip} IS NULL THEN NULL \
                     WHEN family({ip}) = 4 THEN text(network(set_masklen({ip}, 24))) \
                     WHEN family({ip}) = 6 THEN text(network(set_masklen({ip}, 64))) \
                     ELSE NULL END, 'Unknown')"
                )
            }
            Self::AvailabilityChangedAt => {
                "date_bin('5 minutes'::interval, availability_changed_at AT TIME ZONE 'UTC', '1970-01-01 00:00:00+00'::timestamptz)".to_string()
            }
            Self::ClassificationSource => {
                "COALESCE(NULLIF(trim(metadata->>'classification_source'), ''), NULLIF(trim(metadata->'passive_classification'->>'source'), ''), 'Unknown')".to_string()
            }
            Self::PassiveOsFamily => {
                "COALESCE(NULLIF(trim(os->'passive_fingerprint'->>'family'), ''), NULLIF(trim(metadata->'passive_fingerprint'->'os'->>'family'), ''), NULLIF(trim(metadata->'passive_fingerprint'->'tcp'->>'os_family'), ''), NULLIF(trim(metadata->>'passive_fingerprint.os.family'), ''), NULLIF(trim(metadata->>'passive_fingerprint.tcp.os_family'), ''), 'Unknown')".to_string()
            }
            Self::Ja4 => {
                "COALESCE(NULLIF(trim(metadata->'passive_fingerprint'->'tls'->>'ja4'), ''), NULLIF(trim(metadata->>'passive_fingerprint.tls.ja4'), ''), 'Unknown')".to_string()
            }
            Self::Hassh => {
                "COALESCE(NULLIF(trim(metadata->'passive_fingerprint'->'ssh'->>'hassh'), ''), NULLIF(trim(metadata->'passive_fingerprint'->'ssh'->>'hassh_server'), ''), NULLIF(trim(metadata->>'passive_fingerprint.ssh.hassh'), ''), 'Unknown')".to_string()
            }
            Self::ConfidenceTier => {
                "COALESCE(NULLIF(trim(metadata->'classification_chain'->>'confidence_tier'), ''), 'Unknown')".to_string()
            }
            // Devices missing the key group together under 'Unknown' rather
            // than being dropped, matching how `type` and `vendor_name` behave.
            Self::Jsonb { column, key } => {
                format!("COALESCE({column}->>'{key}', 'Unknown')")
            }
        }
    }

    pub(super) fn response_key(&self) -> String {
        match self {
            Self::Type => "type".to_string(),
            Self::VendorName => "vendor_name".to_string(),
            Self::RiskLevel => "risk_level".to_string(),
            Self::Availability => "availability".to_string(),
            Self::IsAvailable => "is_available".to_string(),
            Self::IsActive => "is_active".to_string(),
            Self::GatewayId => "gateway_id".to_string(),
            Self::Network => "network".to_string(),
            Self::AvailabilityChangedAt => "availability_changed_at".to_string(),
            Self::ClassificationSource => "classification_source".to_string(),
            Self::PassiveOsFamily => "passive_os_family".to_string(),
            Self::Ja4 => "ja4".to_string(),
            Self::Hassh => "hassh".to_string(),
            Self::ConfidenceTier => "confidence_tier".to_string(),
            Self::Jsonb { column, key } => format!("{column}.{key}"),
        }
    }

    pub(super) fn matches_order_field(&self, field: &str) -> bool {
        match self {
            // Arbitrary JSONB keys are case-sensitive, so `tags.Gate` and
            // `tags.gate` are different sort targets just as they are
            // different filter and GROUP BY targets.
            Self::Jsonb { .. } => self.response_key() == field,
            _ => self.response_key().eq_ignore_ascii_case(field),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_scalar_group_fields() {
        assert_eq!(
            DeviceGroupField::from_str("type"),
            Some(DeviceGroupField::Type)
        );
        assert_eq!(
            DeviceGroupField::from_str("VENDOR"),
            Some(DeviceGroupField::VendorName)
        );
        assert_eq!(
            DeviceGroupField::from_str("classification_source"),
            Some(DeviceGroupField::ClassificationSource)
        );
        assert_eq!(
            DeviceGroupField::from_str("passive_os_family"),
            Some(DeviceGroupField::PassiveOsFamily)
        );
        assert_eq!(
            DeviceGroupField::from_str("JA4"),
            Some(DeviceGroupField::Ja4)
        );
        assert_eq!(
            DeviceGroupField::from_str("hassh"),
            Some(DeviceGroupField::Hassh)
        );
        assert_eq!(
            DeviceGroupField::from_str("confidence_tier"),
            Some(DeviceGroupField::ConfidenceTier)
        );
    }

    #[test]
    fn parses_jsonb_group_fields() {
        let field = DeviceGroupField::from_str("tags.gate").expect("tags.gate should parse");
        assert_eq!(field.column(), "COALESCE(tags->>'gate', 'Unknown')");
        assert_eq!(field.response_key(), "tags.gate");

        let field =
            DeviceGroupField::from_str("metadata.integration_type").expect("metadata should parse");
        assert_eq!(
            field.column(),
            "COALESCE(metadata->>'integration_type', 'Unknown')"
        );

        let upper = DeviceGroupField::from_str("tags.Gate").expect("tags.Gate should parse");
        assert!(upper.matches_order_field("tags.Gate"));
        assert!(!upper.matches_order_field("tags.gate"));
    }

    #[test]
    fn rejects_unknown_jsonb_columns() {
        assert_eq!(DeviceGroupField::from_str("os.name"), None);
        assert_eq!(DeviceGroupField::from_str("hw_info.serial_number"), None);
    }

    #[test]
    fn rejects_keys_that_could_break_out_of_the_sql_literal() {
        for key in [
            "tags.",
            "tags.a'b",
            "tags.a; DROP TABLE ocsf_devices --",
            "tags.a.b",
            "tags.a b",
        ] {
            assert_eq!(
                DeviceGroupField::from_str(key),
                None,
                "{key} must be rejected"
            );
        }
    }

    #[test]
    fn rejects_keys_longer_than_the_jsonb_key_limit() {
        let long_key = format!("tags.{}", "a".repeat(65));
        assert_eq!(DeviceGroupField::from_str(&long_key), None);
    }
}
