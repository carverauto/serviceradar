// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Parser, diff, and compliance calls run on DirtyCpu with `catch_unwind`.
//! Structured v2/v3 and AST payloads travel as JSON strings to keep the
//! cross-language shapes stable. The separate `kill_os_pid` binding lets the
//! CUE pool terminate a stalled worker without an external kill executable.

#[cfg(panic = "abort")]
compile_error!("network_config_nif requires panic=unwind to contain native panics");

use std::io::{self, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};

use network_config_downparser::{
    detect_vendor, diff_configs, diff_stanzas, diff_yang_json as downparser_diff_yang_json,
    evaluate_compliance, normalize_for_hash, parse, parse_to_ast, parse_v2, parse_v3, sha256_hex,
    ComplianceRule, ConfigStanza, InterfaceFact, SyntaxFamily, DEFAULT_AST_MAX_BYTES,
};
use rustler::{NifMap, NifTaggedEnum};
use std::str::FromStr;

const MAX_AST_SERIALIZED_JSON_BYTES: usize = DEFAULT_AST_MAX_BYTES * 4;

struct BoundedJsonWriter {
    buf: Vec<u8>,
    max_bytes: usize,
}

impl BoundedJsonWriter {
    fn new(max_bytes: usize) -> Self {
        Self {
            buf: Vec::new(),
            max_bytes,
        }
    }

    fn into_string(self) -> Result<String, String> {
        String::from_utf8(self.buf).map_err(|e| e.to_string())
    }
}

impl Write for BoundedJsonWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if self.buf.len().saturating_add(data.len()) > self.max_bytes {
            return Err(io::Error::new(
                io::ErrorKind::FileTooLarge,
                format!(
                    "serialized AST JSON exceeds budget of {} bytes",
                    self.max_bytes
                ),
            ));
        }
        self.buf.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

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

#[derive(Clone, Debug, PartialEq, Eq, NifTaggedEnum)]
pub enum NifUnitResult {
    Ok,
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
fn parse_to_ast_json(body: String, syntax_family: String) -> JsonResult {
    parse_to_ast_json_impl(body, syntax_family)
}

fn parse_to_ast_json_impl(body: String, syntax_family: String) -> JsonResult {
    match catch_unwind(AssertUnwindSafe(|| {
        let family = SyntaxFamily::from_str(&syntax_family).map_err(|e| e.to_string())?;
        let out = parse_to_ast(&body, family).map_err(|e| e.to_string())?;
        let mut writer = BoundedJsonWriter::new(MAX_AST_SERIALIZED_JSON_BYTES);
        serde_json::to_writer(&mut writer, &out).map_err(|e| e.to_string())?;
        writer.into_string()
    })) {
        Ok(Ok(json)) => JsonResult::Ok(json),
        Ok(Err(err)) => JsonResult::Error(err),
        Err(_) => JsonResult::Error("network config downparser AST panicked".to_string()),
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

#[rustler::nif]
fn kill_os_pid(pid: i32) -> NifUnitResult {
    kill_os_pid_impl(pid)
}

fn kill_os_pid_impl(pid: i32) -> NifUnitResult {
    if pid <= 1 || pid == std::process::id() as i32 {
        return NifUnitResult::Error("refusing to signal invalid pid".to_string());
    }
    let rc = unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) };
    if rc == 0 {
        return NifUnitResult::Ok;
    }
    let err = io::Error::last_os_error();
    if err.raw_os_error() == Some(libc::ESRCH) {
        NifUnitResult::Ok
    } else {
        NifUnitResult::Error(err.to_string())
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
    use super::{
        kill_os_pid_impl, parse_running_config_impl, parse_to_ast_json_impl, JsonResult,
        NifUnitResult,
    };
    use std::process::Command;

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

    #[test]
    fn parse_to_ast_json_impl_roundtrips_and_rejects_unknown_family() {
        match parse_to_ast_json_impl(
            "hostname leaf01.example.net\n".to_string(),
            "indent".to_string(),
        ) {
            JsonResult::Ok(json) => {
                let parsed: serde_json::Value = serde_json::from_str(&json).expect("valid json");
                assert_eq!(parsed["parser_version"], "config_ast_v1");
                assert_eq!(parsed["syntax_family"], "indent");
                assert_eq!(parsed["root"]["children"][0]["tag"], "hostname");
            }
            other => panic!("expected Ok json, got {other:?}"),
        }

        match parse_to_ast_json_impl("hostname r1\n".to_string(), "bogus".to_string()) {
            JsonResult::Error(msg) => assert!(msg.contains("unsupported syntax family")),
            other => panic!("expected Error, got {other:?}"),
        }
    }

    #[test]
    fn kill_os_pid_impl_rejects_invalid_pids_and_kills_child() {
        for bad in [0, -1, 1, std::process::id() as i32] {
            assert_eq!(
                kill_os_pid_impl(bad),
                NifUnitResult::Error("refusing to signal invalid pid".to_string())
            );
        }

        let mut child = Command::new("sleep")
            .arg("30")
            .spawn()
            .expect("spawn sleep subprocess");
        let pid = child.id() as i32;
        assert_eq!(kill_os_pid_impl(pid), NifUnitResult::Ok);
        let status = child.wait().expect("wait terminated child");
        assert!(!status.success());
        // Already exited process (ESRCH) also returns Ok.
        assert_eq!(kill_os_pid_impl(pid), NifUnitResult::Ok);
    }
}
