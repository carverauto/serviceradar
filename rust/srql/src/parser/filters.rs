use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp, FilterValue},
};

pub(super) const MAX_FILTER_LIST_VALUES: usize = 200;

pub(super) fn build_filter(key: &str, value: FilterValue) -> Result<Filter> {
    let mut field = key.trim();
    let mut negated = false;
    if let Some(stripped) = field.strip_prefix('!') {
        field = stripped;
        negated = true;
    }

    let (op, final_value) = match value {
        FilterValue::Scalar(v) => {
            if v.starts_with(">=")
                || v.starts_with('>')
                || v.starts_with("<=")
                || v.starts_with('<')
            {
                if negated {
                    return Err(ServiceError::InvalidRequest(format!(
                        "negated range comparison is not supported for '{field}'"
                    )));
                }
                if let Some(stripped) = v.strip_prefix(">=") {
                    (FilterOp::Gte, FilterValue::Scalar(stripped.to_string()))
                } else if let Some(stripped) = v.strip_prefix('>') {
                    (FilterOp::Gt, FilterValue::Scalar(stripped.to_string()))
                } else if let Some(stripped) = v.strip_prefix("<=") {
                    (FilterOp::Lte, FilterValue::Scalar(stripped.to_string()))
                } else {
                    let stripped = v.strip_prefix('<').unwrap_or(&v);
                    (FilterOp::Lt, FilterValue::Scalar(stripped.to_string()))
                }
            } else if v.contains('%') && supports_implicit_like(field) {
                if negated {
                    (FilterOp::NotLike, FilterValue::Scalar(v))
                } else {
                    (FilterOp::Like, FilterValue::Scalar(v))
                }
            } else if negated {
                (FilterOp::NotEq, FilterValue::Scalar(v))
            } else {
                (FilterOp::Eq, FilterValue::Scalar(v))
            }
        }
        FilterValue::List(_) => {
            if negated {
                (FilterOp::NotIn, value)
            } else {
                (FilterOp::In, value)
            }
        }
    };

    Ok(Filter {
        field: normalize_field_name(field),
        op,
        value: final_value,
    })
}

pub(super) fn promote_entity_wildcards(entity: &Entity, filters: &mut [Filter]) {
    let field_matches = match entity {
        Entity::CameraSources => is_camera_sources_text_field,
        Entity::HorizonBgp => is_horizon_bgp_text_field,
        Entity::NetworkConfigRevisions | Entity::NetworkConfigStanzas => is_ncm_text_field,
        _ => return,
    };

    for filter in filters {
        let has_wildcard = matches!(&filter.value, FilterValue::Scalar(v) if v.contains('%'));
        if has_wildcard && field_matches(&filter.field) {
            match filter.op {
                FilterOp::Eq => filter.op = FilterOp::Like,
                FilterOp::NotEq => filter.op = FilterOp::NotLike,
                _ => {}
            }
        }
    }
}

fn is_camera_sources_text_field(field: &str) -> bool {
    matches!(field, "display_name" | "region")
}

fn is_ncm_text_field(field: &str) -> bool {
    matches!(field, "text")
}

fn is_horizon_bgp_text_field(field: &str) -> bool {
    matches!(
        field,
        "event_id"
            | "kind"
            | "level"
            | "prefix"
            | "rpki_status"
            | "caida_leak_inference"
            | "watchlist_id"
            | "client_label"
            | "pathsense_band"
            | "pathsense_model_date"
    )
}

/// Field names are case-insensitive, but a JSONB sub-key is not.
///
/// `tags.<key>` and `metadata.<key>` address arbitrary keys that ingestion
/// stores with whatever casing the operator used, and Postgres JSONB lookups
/// are case-sensitive -- so lowercasing the key turns `tags.Gate` into a probe
/// for `tags->>'gate'` that silently matches nothing. Only the namespace is
/// folded. Fixed dotted fields (`os.name`, `hw_info.cpu_type`) name real
/// columns and stay fully folded.
pub(super) fn normalize_field_name(field: &str) -> String {
    const DYNAMIC_JSONB_NAMESPACES: [&str; 2] = ["tags", "metadata"];

    if let Some((namespace, key)) = field.split_once('.') {
        let namespace = namespace.to_lowercase();
        if DYNAMIC_JSONB_NAMESPACES.contains(&namespace.as_str()) {
            return format!("{namespace}.{key}");
        }
    }

    field.to_lowercase()
}

fn supports_implicit_like(field: &str) -> bool {
    let field = field.to_ascii_lowercase();
    if field.starts_with("metadata.") || field.starts_with("tags.") {
        return true;
    }

    matches!(
        field.as_str(),
        "activity"
            | "addon_id"
            | "addon_name"
            | "agent_id"
            | "agent_label"
            | "agent_uid"
            | "allowed_origin"
            | "allowed_origins"
            | "aos_version"
            | "app"
            | "application"
            | "applicability_reason"
            | "architecture"
            | "assessment"
            | "assigned_version"
            | "assignment_id"
            | "attributes"
            | "authority"
            | "binary_package"
            | "body"
            | "category"
            | "canonical_origin"
            | "cert_fingerprint"
            | "cert_fingerprint_sha256"
            | "cert_serial"
            | "cert_serial_number"
            | "check_name"
            | "check_slug"
            | "classification"
            | "classification_source"
            | "cluster"
            | "collector"
            | "component"
            | "advisory_id"
            | "confidence"
            | "content_hash"
            | "coordinate_type"
            | "coordinate_value"
            | "cpe"
            | "cpe_part"
            | "cpe_product"
            | "cpe_vendor"
            | "location_source"
            | "site_code"
            | "site_name"
            | "cpe_version"
            | "cpes"
            | "cve"
            | "cve_id"
            | "degradation_reason"
            | "description"
            | "destination"
            | "device"
            | "device_id"
            | "device_ip"
            | "device_name"
            | "device_uid"
            | "direction"
            | "disposition"
            | "distro"
            | "dst_endpoint_ip"
            | "dst_ip"
            | "dst_port"
            | "due_date"
            | "edge_provider"
            | "endpoint_ip"
            | "endpoint_port"
            | "entity"
            | "environment"
            | "ecosystem"
            | "error"
            | "event"
            | "event_name"
            | "feed_key"
            | "fixed_version"
            | "freshness"
            | "gateway_id"
            | "hassh"
            | "host"
            | "hostname"
            | "id"
            | "ingest_agent_id"
            | "interface"
            | "ip"
            | "ja4"
            | "ja4s"
            | "label"
            | "last_error"
            | "latest_approved_version"
            | "mac"
            | "manager"
            | "message"
            | "metric_name"
            | "metric_type"
            | "model"
            | "mount_point"
            | "name"
            | "namespace"
            | "observed_assignment_id"
            | "observed_state"
            | "observed_version"
            | "outputs"
            | "package"
            | "package_id"
            | "package_identity_key"
            | "package_manager"
            | "package_name"
            | "package_namespace"
            | "package_purl"
            | "package_release"
            | "package_status"
            | "package_type"
            | "package_version"
            | "parent_span_id"
            | "partition"
            | "partition_id"
            | "passive_os"
            | "plugin_id"
            | "plugin_name"
            | "policy_id"
            | "port"
            | "protocol"
            | "protocol_group"
            | "provider"
            | "purl"
            | "purl_canonical"
            | "ransomware_use"
            | "reason_code"
            | "release"
            | "resource"
            | "result_status"
            | "rollout_state"
            | "root_span_id"
            | "runtime"
            | "service"
            | "service_name"
            | "service_namespace"
            | "service_type"
            | "series_key"
            | "severity"
            | "slug"
            | "source"
            | "source_package"
            | "source_scope"
            | "source_type"
            | "source_version"
            | "span_id"
            | "span_name"
            | "src_endpoint_ip"
            | "src_ip"
            | "src_port"
            | "srql_query"
            | "status"
            | "summary"
            | "target"
            | "target_device_ip"
            | "target_ip"
            | "target_key"
            | "title"
            | "tls_issuer"
            | "trace_id"
            | "type"
            | "device_type"
            | "uid"
            | "update_policy"
            | "vendor"
            | "vendor_name"
            | "verdict"
            | "verification_status"
            | "version"
            | "version_scheme"
            | "installed_version"
            | "os.name"
            | "os.version"
            | "os.type"
            | "hw_info.serial_number"
            | "hw_info.cpu_type"
            | "hw_info.cpu_architecture"
            | "vlan_uid"
            | "fact_key"
            | "switch_port_attachment.switch_hostname"
            | "switch_port_attachment.port"
            | "switch_port_attachment.source"
    )
}
