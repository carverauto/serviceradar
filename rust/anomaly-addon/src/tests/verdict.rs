// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use addon_sdk::metric_pb::{Metric, MetricPoint, MetricResource};
use serviceradar_anomaly_core::{ReasonVerdict, SignalVerdict};

use super::support::entry;
use crate::config::ADDON_VERSION;
use crate::engine::{AnomalyEpisode, AnomalyTransition, CusumDirection, CusumDrift};
use crate::verdict::{anomaly_signal_schema_ref, cusum_drift_record, verdict_record};
use serviceradar_anomaly_engine::identity::{safe_component, series_key_for};

#[derive(Debug, PartialEq, Eq)]
struct AddonManifest {
    id: String,
    version: String,
    signal_schemas: Vec<ManifestSignalSchema>,
}

#[derive(Debug, PartialEq, Eq)]
struct ManifestSignalSchema {
    id: String,
    version: String,
    signal_type: String,
    payload_kind: String,
    display_contract: String,
    display_contract_id: String,
    display_contract_version: String,
}

fn parse_yaml_scalar(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix('"') {
        let mut out = String::with_capacity(rest.len());
        let mut chars = rest.chars();
        while let Some(ch) = chars.next() {
            match ch {
                '"' => {
                    let tail = chars.as_str().trim();
                    assert!(
                        tail.is_empty() || tail.starts_with('#'),
                        "unexpected trailing YAML content after quoted scalar: {raw}"
                    );
                    return out;
                }
                '\\' => match chars.next() {
                    Some('"') => out.push('"'),
                    Some('\\') => out.push('\\'),
                    Some('n') => out.push('\n'),
                    Some('r') => out.push('\r'),
                    Some('t') => out.push('\t'),
                    Some(other) => {
                        out.push('\\');
                        out.push(other);
                    }
                    None => out.push('\\'),
                },
                other => out.push(other),
            }
        }
        panic!("unterminated double-quoted YAML scalar: {raw}");
    }
    if let Some(rest) = trimmed.strip_prefix('\'') {
        let mut out = String::with_capacity(rest.len());
        let mut chars = rest.chars().peekable();
        while let Some(ch) = chars.next() {
            if ch == '\'' {
                if chars.peek() == Some(&'\'') {
                    chars.next();
                    out.push('\'');
                } else {
                    let tail: String = chars.collect();
                    let tail = tail.trim();
                    assert!(
                        tail.is_empty() || tail.starts_with('#'),
                        "unexpected trailing YAML content after quoted scalar: {raw}"
                    );
                    return out;
                }
            } else {
                out.push(ch);
            }
        }
        panic!("unterminated single-quoted YAML scalar: {raw}");
    }
    let mut end = trimmed.len();
    for (idx, ch) in trimmed.char_indices() {
        if ch == '#' && idx > 0 && trimmed[..idx].ends_with(|c: char| c.is_whitespace()) {
            end = idx;
            break;
        }
    }
    trimmed[..end].trim().to_owned()
}

fn is_block_scalar(raw: &str) -> bool {
    matches!(raw.trim(), ">" | ">-" | ">+" | "|" | "|-" | "|+")
}

fn split_yaml_mapping(line: &str) -> Option<(&str, &str)> {
    let (key, rest) = line.split_once(':')?;
    if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
        return None;
    }
    let key = key.trim();
    if key.is_empty() {
        return None;
    }
    Some((key, rest.trim()))
}

fn parse_addon_manifest(yaml: &str) -> AddonManifest {
    let mut root = std::collections::BTreeMap::<String, String>::new();
    let mut schemas = Vec::<std::collections::BTreeMap<String, String>>::new();
    let mut block_scalar_indent: Option<usize> = None;
    let mut in_signal_schemas = false;
    let mut item_indent: Option<usize> = None;

    for raw_line in yaml.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw_line.bytes().take_while(|b| *b == b' ').count();
        if let Some(parent_indent) = block_scalar_indent {
            if indent > parent_indent {
                continue;
            }
            block_scalar_indent = None;
        }
        if indent == 0 && matches!(trimmed, "---" | "...") {
            continue;
        }
        if in_signal_schemas {
            if indent == 0 {
                in_signal_schemas = false;
                item_indent = None;
            } else if trimmed == "-" || trimmed.starts_with("- ") || trimmed.starts_with("-\t") {
                if item_indent.is_none() || item_indent == Some(indent) {
                    item_indent = Some(indent);
                    let mut entry = std::collections::BTreeMap::new();
                    let rest = trimmed[1..].trim();
                    if let Some((key, value)) = split_yaml_mapping(rest) {
                        if is_block_scalar(value) {
                            block_scalar_indent = Some(indent);
                        } else if !value.is_empty() {
                            entry.insert(key.to_owned(), parse_yaml_scalar(value));
                        }
                    }
                    schemas.push(entry);
                    continue;
                }
            } else if let Some(cur_indent) = item_indent
                && indent > cur_indent
                && let Some(current) = schemas.last_mut()
                && let Some((key, value)) = split_yaml_mapping(trimmed)
            {
                if is_block_scalar(value) {
                    block_scalar_indent = Some(indent);
                } else if !value.is_empty() {
                    current.insert(key.to_owned(), parse_yaml_scalar(value));
                }
                continue;
            }
        }

        if indent == 0
            && let Some((key, value)) = split_yaml_mapping(trimmed)
        {
            if key == "signal_schemas" && value.is_empty() {
                in_signal_schemas = true;
                item_indent = None;
            } else if is_block_scalar(value) {
                block_scalar_indent = Some(indent);
            } else if !value.is_empty() {
                root.insert(key.to_owned(), parse_yaml_scalar(value));
            }
        }
    }

    let req = |map: &std::collections::BTreeMap<String, String>, key: &str| {
        map.get(key)
            .cloned()
            .unwrap_or_else(|| panic!("manifest is missing key {key}"))
    };

    AddonManifest {
        id: req(&root, "id"),
        version: req(&root, "version"),
        signal_schemas: schemas
            .into_iter()
            .map(|entry| ManifestSignalSchema {
                id: req(&entry, "id"),
                version: req(&entry, "version"),
                signal_type: req(&entry, "signal_type"),
                payload_kind: req(&entry, "payload_kind"),
                display_contract: req(&entry, "display_contract"),
                display_contract_id: req(&entry, "display_contract_id"),
                display_contract_version: req(&entry, "display_contract_version"),
            })
            .collect(),
    }
}

#[test]
fn emitted_detection_ref_matches_the_shipped_manifest_and_contract() {
    let manifest =
        parse_addon_manifest(include_str!("../../../../addons/anomaly-addon/addon.yaml"));
    let contract: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../addons/anomaly-addon/display/detection_finding.display.json"
    ))
    .expect("detection display contract json");
    let expected_schema_id = contract["schema_id"].as_str().expect("contract schema_id");
    let selected = manifest
        .signal_schemas
        .iter()
        .find(|schema| schema.id == expected_schema_id)
        .unwrap_or_else(|| panic!("manifest missing expected schema {expected_schema_id}"));
    let signal_ref = anomaly_signal_schema_ref();

    assert_eq!(signal_ref.producer_id, manifest.id);
    assert_eq!(signal_ref.producer_version, manifest.version);
    assert_eq!(signal_ref.schema_id, selected.id);
    assert_eq!(signal_ref.schema_version, selected.version);
    assert_eq!(signal_ref.signal_type, selected.signal_type);
    assert_eq!(signal_ref.payload_kind, selected.payload_kind);
    assert_eq!(signal_ref.display_contract, selected.display_contract);
    assert_eq!(signal_ref.display_contract_id, selected.display_contract_id);
    assert_eq!(
        signal_ref.display_contract_version,
        selected.display_contract_version
    );
    assert_eq!(contract["schema_id"].as_str(), Some(selected.id.as_str()));
    assert_eq!(
        contract["schema_version"].as_str(),
        Some(selected.version.as_str())
    );
    assert_eq!(
        contract["id"].as_str(),
        Some(selected.display_contract_id.as_str())
    );
    assert_eq!(
        contract["version"].as_str(),
        Some(selected.display_contract_version.as_str())
    );

    let reformatted = parse_addon_manifest(&format!(
        "---\nid: '{}'\nversion: \"{}\" # inline comment\ndescription: |\n  - id: fake\nsignal_schemas:\n    -\n      version: '{}'\n      id: \"{}\"\n      signal_type: {}\n      payload_kind: '{}'\n      display_contract: \"{}\"\n      display_contract_id: {}\n      display_contract_version: \"{}\"\n",
        manifest.id,
        manifest.version,
        selected.version,
        selected.id,
        selected.signal_type,
        selected.payload_kind,
        selected.display_contract,
        selected.display_contract_id,
        selected.display_contract_version,
    ));
    assert_eq!(reformatted.id, manifest.id);
    assert_eq!(reformatted.version, manifest.version);
    assert_eq!(reformatted.signal_schemas.len(), 1);
    assert_eq!(&reformatted.signal_schemas[0], selected);
}

mod evidence_fields;
mod identity;
mod severity;
