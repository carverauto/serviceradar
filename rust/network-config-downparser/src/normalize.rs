/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Vendor detection, volatile-header normalization (for content hashing only;
//! stored backup bodies remain verbatim), SHA-256 hashing, and trace-only
//! secret redaction.

use regex::Regex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::sync::OnceLock;

/// Recognized vendor CLI configuration syntaxes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VendorSyntax {
    CiscoIos,
    CiscoNxos,
    CiscoIosxr,
    AristaEos,
    JuniperJunos,
    Vyos,
    MikrotikRouteros,
    NokiaSrl,
    Unknown,
}

impl VendorSyntax {
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::CiscoIos => "cisco_ios",
            Self::CiscoNxos => "cisco_nxos",
            Self::CiscoIosxr => "cisco_iosxr",
            Self::AristaEos => "arista_eos",
            Self::JuniperJunos => "juniper_junos",
            Self::Vyos => "vyos",
            Self::MikrotikRouteros => "mikrotik_routeros",
            Self::NokiaSrl => "nokia_srl",
            Self::Unknown => "unknown",
        }
    }

    #[must_use]
    pub fn from_hint(hint: &str) -> Option<Self> {
        let h = hint.trim().to_ascii_lowercase().replace('-', "_");
        match h.as_str() {
            "cisco_ios" | "ios" | "ios_xe" | "iosxe" | "cisco_iosxe" | "cisco_ios_xe" => {
                Some(Self::CiscoIos)
            }
            "cisco_nxos" | "nxos" | "nx_os" => Some(Self::CiscoNxos),
            "cisco_iosxr" | "iosxr" | "ios_xr" | "xr" => Some(Self::CiscoIosxr),
            "arista_eos" | "eos" | "arista" | "ceos" => Some(Self::AristaEos),
            "juniper_junos" | "junos" | "juniper" => Some(Self::JuniperJunos),
            "vyos" => Some(Self::Vyos),
            "mikrotik_routeros" | "routeros" | "mikrotik" => Some(Self::MikrotikRouteros),
            "nokia_srl" | "srl" | "sr_linux" | "srlinux" | "nokia" => Some(Self::NokiaSrl),
            _ => None,
        }
    }
}

/// Detect vendor syntax from an optional explicit hint or configuration markers.
#[must_use]
pub fn detect_vendor(body: &str, hint: Option<&str>) -> VendorSyntax {
    if let Some(h) = hint
        && let Some(vendor) = VendorSyntax::from_hint(h)
    {
        return vendor;
    }

    let mut has_routeros_section = false;
    let mut has_srl = false;
    let mut has_junos_set = false;
    let mut has_vyos_set = false;
    let mut has_iosxr = false;
    let mut has_nxos = false;
    let mut has_eos = false;
    let mut has_brace = false;
    let mut has_ios = false;

    for raw in body.lines().take(200) {
        let line = raw.trim();
        let lower = line.to_ascii_lowercase();

        if lower.starts_with("/interface")
            || lower.starts_with("/ip ")
            || lower.starts_with("/routing ")
            || lower.contains("by routeros")
        {
            has_routeros_section = true;
        }
        if lower.starts_with("set / ")
            || lower.starts_with("network-instance ")
            || lower.starts_with("interface ethernet-1/")
        {
            has_srl = true;
        }
        if lower.starts_with("set interfaces ") && lower.contains(" unit ") {
            has_junos_set = true;
        }
        if lower.starts_with("set interfaces ")
            && (lower.contains(" address ") || lower.contains(" description "))
            && !lower.contains(" unit ")
        {
            has_vyos_set = true;
        }
        if lower.starts_with("!! ios xr") || lower.starts_with("end-policy") {
            has_iosxr = true;
        }
        if lower.starts_with("!command: show running-config")
            || lower.starts_with("feature ")
            || lower.starts_with("version ") && lower.contains("nx")
        {
            has_nxos = true;
        }
        if lower.starts_with("! device:") || lower.starts_with("transceiver qsfp") {
            has_eos = true;
        }
        if lower.starts_with("interfaces {") || lower.starts_with("protocols {") {
            has_brace = true;
        }
        if lower.starts_with("interface ")
            || lower.starts_with("hostname ")
            || lower.starts_with("ip access-list ")
            || lower.starts_with("router bgp ")
        {
            has_ios = true;
        }
    }

    if has_routeros_section {
        VendorSyntax::MikrotikRouteros
    } else if has_srl {
        VendorSyntax::NokiaSrl
    } else if has_vyos_set {
        VendorSyntax::Vyos
    } else if has_junos_set || has_brace {
        VendorSyntax::JuniperJunos
    } else if has_iosxr {
        VendorSyntax::CiscoIosxr
    } else if has_nxos {
        VendorSyntax::CiscoNxos
    } else if has_eos {
        VendorSyntax::AristaEos
    } else if has_ios {
        VendorSyntax::CiscoIos
    } else {
        VendorSyntax::Unknown
    }
}

/// Normalize volatile header/timestamp lines purely for deterministic content
/// hashing. Never store the returned text in place of the verbatim config body.
#[must_use]
pub fn normalize_for_hash(body: &str, vendor: VendorSyntax) -> String {
    let normalized_newlines = body.replace("\r\n", "\n").replace('\r', "\n");
    let mut kept = Vec::new();

    for line in normalized_newlines.lines() {
        if is_volatile_line(line, vendor) {
            continue;
        }
        kept.push(line.trim_end());
    }

    // Trim leading/trailing blank lines caused by stripped headers.
    while kept.first().is_some_and(|l| l.is_empty()) {
        kept.remove(0);
    }
    while kept.last().is_some_and(|l| l.is_empty()) {
        kept.pop();
    }

    if kept.is_empty() {
        String::new()
    } else {
        let mut out = kept.join("\n");
        out.push('\n');
        out
    }
}

fn is_volatile_line(line: &str, vendor: VendorSyntax) -> bool {
    let trimmed = line.trim();
    let lower = trimmed.to_ascii_lowercase();

    if lower.starts_with("! last configuration change at ")
        || lower.starts_with("! nvram config last updated at ")
        || lower.starts_with("! time: ")
        || lower.starts_with("! running configuration last done at:")
        || lower.starts_with("! startup configuration last done at:")
        || lower.starts_with("current configuration :")
        || lower.starts_with("building configuration...")
        || lower.starts_with("## last commit:")
        || lower.starts_with("!! last configuration change at ")
        || lower.starts_with("!! ios xr configuration ")
        || lower.starts_with("// vyos-config-version:")
    {
        return true;
    }

    if vendor == VendorSyntax::MikrotikRouteros
        && trimmed.starts_with('#')
        && lower.contains("by routeros")
    {
        return true;
    }

    if vendor == VendorSyntax::CiscoNxos && lower.starts_with("!time:") {
        return true;
    }

    false
}

/// Lowercase SHA-256 hex digest of UTF-8 text.
#[must_use]
pub fn sha256_hex(text: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(text.as_bytes());
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

/// Redact secret-bearing directive values strictly for ephemeral execution traces
/// and logs. Stored backups in `platform.network_config_revisions.body` and
/// `platform.network_config_stanzas.body` MUST stay verbatim.
#[must_use]
pub fn redact_secrets_for_trace(text: &str) -> String {
    static PATTERNS: OnceLock<Vec<(Regex, &'static str)>> = OnceLock::new();
    let patterns = PATTERNS.get_or_init(|| {
        vec![
            (
                Regex::new(r"(?im)^(\s*enable\s+secret(?:\s+level\s+\d+)?(?:\s+\d+)?)\s+\S+(.*)$")
                    .expect("valid regex"),
                "$1 [REDACTED]$2",
            ),
            (
                Regex::new(
                    r"(?im)^(\s*(?:username\s+\S+(?:\s+privilege\s+\d+)?\s+)?(?:secret|password)(?:\s+\d+)?)\s+\S+(.*)$",
                )
                .expect("valid regex"),
                "$1 [REDACTED]$2",
            ),
            (
                Regex::new(r"(?im)^(\s*snmp-server\s+community)\s+\S+(.*)$").expect("valid regex"),
                "$1 [REDACTED]$2",
            ),
            (
                Regex::new(
                    r"(?im)^(\s*(?:tacacs(?:-server)?|radius(?:-server)?|neighbor\s+\S+\s+password|key|authentication-key|pre-shared-key).*?\b(?:key|password|secret)(?:\s+\d+)?)\s+\S+(.*)$",
                )
                .expect("valid regex"),
                "$1 [REDACTED]$2",
            ),
        ]
    });

    let mut out = text.to_string();
    for (re, replacement) in patterns {
        out = re.replace_all(&out, *replacement).into_owned();
    }
    out
}
