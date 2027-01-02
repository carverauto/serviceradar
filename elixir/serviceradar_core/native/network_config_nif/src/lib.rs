// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Thin Rustler ABI over `network-config-downparser` v1/v2/v3. DirtyCpu,
//! `catch_unwind` per call. Structured v2/v3 payloads travel as JSON strings so
//! cross-language shapes stay stable and simple.

#[cfg(panic = "abort")]
compile_error!("network_config_nif requires panic=unwind to contain native panics");

use std::panic::{AssertUnwindSafe, catch_unwind};

use network_config_downparser::{
    ComplianceRule, ConfigStanza, InterfaceFact, detect_vendor, diff_configs, diff_stanzas,
    diff_yang_json as downparser_diff_yang_json, evaluate_compliance, normalize_for_hash, parse,
    parse_v2, parse_v3, sha256_hex,
};
use rustler::{NifMap, NifTaggedEnum};

#[derive(Clone, Debug, NifMap)]
pub struct NifInterfaceFact {
    pub if_name: String,
    pub ipv4_prefix: Option<String>,
    pub ipv6_prefix: Option<String>,
    pub vlan: Option<i32>,
    pub description: Option<String>,
    pub shutdown: bool,
    pub vrf: Option<String>,
}

#[derive(Clone, Debug, NifTaggedEnum)]
pub enum ParseResult {
    Ok(Vec<NifInterfaceFact>),
    Error(String),
}

#[derive(Clone, Debug, NifTaggedEnum)]
pub enum JsonResult {
    Ok(String),
    Error(String),
}

impl From<InterfaceFact> for NifInterfaceFact {
    fn from(fact: InterfaceFact) -> Self {
        Self {
            if_name: fact.if_name,
            ipv4_prefix: fact.ipv4_prefix,
            ipv6_prefix: fact.ipv6_prefix,
            vlan: fact.vlan,
            description: fact.description,
            shutdown: fact.shutdown,
            vrf: fact.vrf,
        }
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn parse_running_config(body: String) -> ParseResult {
    parse_running_config_impl(body)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn parse_config_v2_json(body: String, vendor_hint: Option<String>) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let out = parse_v2(&body, vendor_hint.as_deref());
        serde_json::to_string(&out).map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("network config downparser v2 panicked".to_string()),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn parse_config_v3_json(
    body: String,
    config_format: String,
    vendor_hint: Option<String>,
) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let out = parse_v3(&body, &config_format, vendor_hint.as_deref())?;
        serde_json::to_string(&out).map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("network config downparser v3 panicked".to_string()),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn diff_yang_json(from_body: String, to_body: String) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let diff = downparser_diff_yang_json(&from_body, &to_body)?;
        serde_json::to_string(&diff).map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("diff_yang_json panicked".to_string()),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn normalize_content_hash(body: String, vendor_hint: Option<String>) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let vendor = detect_vendor(&body, vendor_hint.as_deref());
        let hash = sha256_hex(&normalize_for_hash(&body, vendor));
        serde_json::to_string(&serde_json::json!({
            "vendor_syntax": vendor.as_str(),
            "content_hash": hash
        }))
        .map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("normalize_content_hash panicked".to_string()),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn diff_configs_json(from_body: String, to_body: String, context_lines: u32) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let diff = diff_configs(&from_body, &to_body, context_lines as usize);
        serde_json::to_string(&diff).map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("diff_configs panicked".to_string()),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn diff_stanzas_json(prev_json: String, next_json: String) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let prev: Vec<ConfigStanza> =
            serde_json::from_str(&prev_json).map_err(|e| e.to_string())?;
        let next: Vec<ConfigStanza> =
            serde_json::from_str(&next_json).map_err(|e| e.to_string())?;
        let drift = diff_stanzas(&prev, &next);
        serde_json::to_string(&drift).map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("diff_stanzas panicked".to_string()),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn evaluate_compliance_json(body: String, stanzas_json: String, rules_json: String) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let stanzas: Vec<ConfigStanza> =
            serde_json::from_str(&stanzas_json).map_err(|e| e.to_string())?;
        let rules: Vec<ComplianceRule> =
            serde_json::from_str(&rules_json).map_err(|e| e.to_string())?;
        let eval = evaluate_compliance(&body, &stanzas, &rules)?;
        serde_json::to_string(&eval).map_err(|e| e.to_string())
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("evaluate_compliance panicked".to_string()),
    }
}

fn parse_running_config_impl(body: String) -> ParseResult {
    match catch_unwind(AssertUnwindSafe(|| parse(&body))) {
        Ok(facts) => ParseResult::Ok(facts.into_iter().map(NifInterfaceFact::from).collect()),
        Err(_) => {
            ParseResult::Error("network config downparser panicked (call isolated)".to_string())
        }
    }
}

rustler::init!("Elixir.ServiceRadar.NetworkConfig.Native");

#[cfg(test)]
mod tests {
    use super::parse_running_config_impl;

    #[test]
    fn parse_impl_returns_named_facts() {
        let body = "interface GigabitEthernet0/1\n ip address 192.0.2.1 255.255.255.0\n";
        match parse_running_config_impl(body.to_string()) {
            super::ParseResult::Ok(facts) => {
                assert_eq!(facts.len(), 1);
                assert_eq!(facts[0].if_name, "GigabitEthernet0/1");
                assert_eq!(facts[0].ipv4_prefix.as_deref(), Some("192.0.2.0/24"));
                assert!(!facts[0].shutdown);
            }
            other => panic!("expected Ok facts, got {other:?}"),
        }
    }

    #[test]
    fn empty_body_is_ok_empty() {
        match parse_running_config_impl(String::new()) {
            super::ParseResult::Ok(facts) => assert!(facts.is_empty()),
            other => panic!("expected Ok facts, got {other:?}"),
        }
    }
}
