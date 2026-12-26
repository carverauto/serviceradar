#[cfg(panic = "abort")]
compile_error!("rule_index_nif requires panic=unwind to contain native panics");

use rustler::{Resource, ResourceArc};
use serde::Serialize;
use serde_json::{Map, Value};
use serviceradar_rule_index::{
    CandidateMatch, CompiledRuleIndex, LogMatchOutput, PromotionMatch, RecordView, RuleSetSnapshot,
};
use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};

struct CompiledIndexResource(CompiledRuleIndex);

#[rustler::resource_impl]
impl Resource for CompiledIndexResource {}

#[derive(Serialize)]
struct CandidateDto {
    rule_id: String,
    rule_revision: u64,
    group_key: String,
    group_values: BTreeMap<String, String>,
    metric_violation_increment: Option<u32>,
    metric_condition_details: Option<Map<String, Value>>,
    recovery_match: bool,
    requires_seasonal_disposition: bool,
    rule_read_fields: Vec<String>,
}

impl From<CandidateMatch> for CandidateDto {
    fn from(m: CandidateMatch) -> Self {
        Self {
            rule_id: m.rule_id,
            rule_revision: m.rule_revision,
            group_key: m.group_key,
            group_values: m.group_values,
            metric_violation_increment: m.metric_violation_increment,
            metric_condition_details: m.metric_condition_details,
            recovery_match: m.recovery_match,
            requires_seasonal_disposition: m.requires_seasonal_disposition,
            rule_read_fields: m.rule_read_fields.to_vec(),
        }
    }
}

#[derive(Serialize)]
struct PromotionDto {
    rule_id: String,
    rule_revision: u64,
    rule_name: String,
    priority: i64,
    event_overrides: Map<String, Value>,
    should_create_promotion_alert: bool,
    alert_config: Option<Map<String, Value>>,
    resolved_severity_id: i64,
    rule_read_fields: Vec<String>,
}

impl From<PromotionMatch> for PromotionDto {
    fn from(p: PromotionMatch) -> Self {
        Self {
            rule_id: p.rule_id,
            rule_revision: p.rule_revision,
            rule_name: p.rule_name,
            priority: p.priority,
            event_overrides: p.event_overrides,
            should_create_promotion_alert: p.should_create_promotion_alert,
            alert_config: p.alert_config,
            resolved_severity_id: p.resolved_severity_id,
            rule_read_fields: p.rule_read_fields.to_vec(),
        }
    }
}

#[derive(Serialize)]
struct LogMatchOutputDto {
    candidates: Vec<CandidateDto>,
    promotions: Vec<PromotionDto>,
}

impl From<LogMatchOutput> for LogMatchOutputDto {
    fn from(out: LogMatchOutput) -> Self {
        Self {
            candidates: out.candidates.into_iter().map(CandidateDto::from).collect(),
            promotions: out.promotions.into_iter().map(PromotionDto::from).collect(),
        }
    }
}

fn contained<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(result) => result,
        Err(_) => Err("rule_index_nif panicked".to_string()),
    }
}

fn compile_from_json(snapshot_json: &str) -> Result<CompiledRuleIndex, String> {
    let snapshot: RuleSetSnapshot = serde_json::from_str(snapshot_json)
        .map_err(|err| format!("invalid rule snapshot json: {err}"))?;
    CompiledRuleIndex::compile(snapshot).map_err(|err| err.to_string())
}

fn parse_record_json(record_json: &str) -> Result<Value, String> {
    serde_json::from_str(record_json).map_err(|err| format!("invalid record json: {err}"))
}

fn match_event_impl(index: &CompiledRuleIndex, record_json: &str) -> Result<String, String> {
    let raw = parse_record_json(record_json)?;
    let view = RecordView::from_event(&raw);
    let matches: Vec<CandidateDto> = index
        .match_event(&view)
        .into_iter()
        .map(CandidateDto::from)
        .collect();
    serde_json::to_string(&matches).map_err(|err| format!("failed to serialize matches: {err}"))
}

fn match_metric_impl(index: &CompiledRuleIndex, record_json: &str) -> Result<String, String> {
    let raw = parse_record_json(record_json)?;
    let view = RecordView::from_metric(&raw);
    let matches: Vec<CandidateDto> = index
        .match_metric(&view)
        .into_iter()
        .map(CandidateDto::from)
        .collect();
    serde_json::to_string(&matches).map_err(|err| format!("failed to serialize matches: {err}"))
}

fn match_log_impl(index: &CompiledRuleIndex, record_json: &str) -> Result<String, String> {
    let raw = parse_record_json(record_json)?;
    let view = RecordView::from_log(&raw);
    let output: LogMatchOutputDto = index.match_log(&view).into();
    serde_json::to_string(&output).map_err(|err| format!("failed to serialize log output: {err}"))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn compile_index(snapshot_json: String) -> Result<ResourceArc<CompiledIndexResource>, String> {
    contained(|| {
        let index = compile_from_json(&snapshot_json)?;
        Ok(ResourceArc::new(CompiledIndexResource(index)))
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn match_event(
    index: ResourceArc<CompiledIndexResource>,
    record_json: String,
) -> Result<String, String> {
    contained(|| match_event_impl(&index.0, &record_json))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn match_metric(
    index: ResourceArc<CompiledIndexResource>,
    record_json: String,
) -> Result<String, String> {
    contained(|| match_metric_impl(&index.0, &record_json))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn match_log(
    index: ResourceArc<CompiledIndexResource>,
    record_json: String,
) -> Result<String, String> {
    contained(|| match_log_impl(&index.0, &record_json))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn preview_match(
    snapshot_json: String,
    signal: String,
    record_json: String,
) -> Result<String, String> {
    contained(|| {
        let index = compile_from_json(&snapshot_json)?;
        match signal.trim().to_ascii_lowercase().as_str() {
            "event" => match_event_impl(&index, &record_json),
            "metric" => match_metric_impl(&index, &record_json),
            "log" => match_log_impl(&index, &record_json),
            other => Err(format!(
                "unsupported signal {other:?}; expected \"event\", \"metric\", or \"log\""
            )),
        }
    })
}

rustler::init!("Elixir.ServiceRadar.Observability.RuleIndexNif");
