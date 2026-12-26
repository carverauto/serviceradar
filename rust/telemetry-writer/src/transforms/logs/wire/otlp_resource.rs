// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Zero-copy scanners for OTLP `Resource`, `InstrumentationScope`, and
//! `serviceradar.metric.v1.StringMapEntry`.

use super::{WIRE_LEN_DELIM, WireError, WireReader, any_value_as_str, push_json_str, read_otlp_kv};

/// Parses a `Resource` message (`repeated KeyValue attributes = 1`) for
/// common OTel service/resource fields without allocating.
#[derive(Default, Clone, Copy)]
pub(crate) struct ResourceFields<'a> {
    pub(crate) service_name: Option<&'a str>,
    pub(crate) service_version: Option<&'a str>,
    pub(crate) service_instance: Option<&'a str>,
    pub(crate) service_namespace: Option<&'a str>,
    pub(crate) deployment_environment: Option<&'a str>,
}

pub(crate) fn scan_resource_fields<'a>(
    resource_bytes: &'a [u8],
) -> Result<ResourceFields<'a>, WireError> {
    let mut out = ResourceFields::default();
    let mut r = WireReader::new(resource_bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == 1 && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r.read_len_delimited()?)?;
            let Some(vb) = v else { continue };
            let Some(s) = any_value_as_str(vb) else {
                continue;
            };
            if s.is_empty() {
                continue;
            }
            match k {
                "service.name" => out.service_name = Some(s),
                "service_name" => {
                    if out.service_name.is_none() {
                        out.service_name = Some(s);
                    }
                }
                "service.version" => out.service_version = Some(s),
                "service_version" => {
                    if out.service_version.is_none() {
                        out.service_version = Some(s);
                    }
                }
                "service.instance.id" => out.service_instance = Some(s),
                "service_instance" => {
                    if out.service_instance.is_none() {
                        out.service_instance = Some(s);
                    }
                }
                "service.namespace" => out.service_namespace = Some(s),
                "deployment.environment.name" => out.deployment_environment = Some(s),
                "deployment.environment" if out.deployment_environment.is_none() => {
                    out.deployment_environment = Some(s);
                }
                _ => {}
            }
        } else {
            r.skip(wt)?;
        }
    }
    Ok(out)
}

/// Scans an `InstrumentationScope` message (`name = 1`, `version = 2`).
pub(crate) fn scan_scope_header(
    scope_bytes: &[u8],
) -> Result<(Option<&str>, Option<&str>, bool), WireError> {
    let mut name = None;
    let mut version = None;
    let mut has_attrs = false;
    let mut r = WireReader::new(scope_bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, WIRE_LEN_DELIM) => {
                let s = r.read_str()?;
                if !s.is_empty() {
                    name = Some(s);
                }
            }
            (2, WIRE_LEN_DELIM) => {
                let s = r.read_str()?;
                if !s.is_empty() {
                    version = Some(s);
                }
            }
            (3, WIRE_LEN_DELIM) => {
                let _ = r.read_len_delimited()?;
                has_attrs = true;
            }
            _ => r.skip(wt)?,
        }
    }
    Ok((name, version, has_attrs))
}

/// Parses a `serviceradar.metric.v1.StringMapEntry` (`key = 1`, `value = 2`).
#[inline]
pub(crate) fn read_string_map_entry(bytes: &[u8]) -> Result<(&str, &str), WireError> {
    let mut r = WireReader::new(bytes);
    let mut key = "";
    let mut val = "";
    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, WIRE_LEN_DELIM) => key = r.read_str()?,
            (2, WIRE_LEN_DELIM) => val = r.read_str()?,
            _ => r.skip(wt)?,
        }
    }
    Ok((key, val))
}

/// Parses a `StringMapEntry` slice list directly into a JSON object in `dst`.
pub(crate) fn write_string_map_entries_json(
    parent_bytes: &[u8],
    field_num: u32,
    dst: &mut String,
) -> Result<(), WireError> {
    let mut r = WireReader::new(parent_bytes);
    let mut first = true;
    dst.push('{');
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == WIRE_LEN_DELIM {
            let (k, v) = read_string_map_entry(r.read_len_delimited()?)?;
            if k.is_empty() {
                continue;
            }
            if !first {
                dst.push(',');
            }
            first = false;
            push_json_str(dst, k);
            dst.push(':');
            push_json_str(dst, v);
        } else {
            r.skip(wt)?;
        }
    }
    dst.push('}');
    Ok(())
}
