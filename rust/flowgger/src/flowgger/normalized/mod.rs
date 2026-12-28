//! Syslog crosses JetStream in OTLP protobuf batches. Input workers encode
//! each record once, tagged with the digest of the rules that ran. The
//! output groups records by digest without decoding their protobuf bodies.
//! A missing ruleset leaves the digest empty and uses the built-in mapping.

pub(crate) mod batch;
pub(crate) mod frame;
mod otlp;
mod row;

#[cfg(test)]
pub(crate) mod tests;

use crate::flowgger::config::Config;
use crate::flowgger::encoder::Encoder;
use crate::flowgger::record::{Record, SDValue};
use serviceradar_zen_normalize::{ActiveRules, Variable, float, number};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

/// The header naming the schema of a normalized batch, and its value.
pub(crate) const SCHEMA_HEADER: (&str, &str) = ("Sr-Log-Schema", "otlp-normalized-v1");
/// The header carrying the digest of the ruleset a batch was normalized with.
pub(crate) const RULESET_HEADER: &str = "Sr-Ruleset-Id";

/// What the embedding collector supplies to normalize syslog itself.
#[derive(Clone)]
pub struct Normalization {
    /// The ruleset to normalize with, once one is active.
    pub rules: Arc<ActiveRules>,
}

impl Default for Normalization {
    fn default() -> Self {
        Self {
            rules: Arc::new(ActiveRules::new("events", "logs.syslog")),
        }
    }
}

/// Encodes a record as a [`frame`].
#[derive(Clone)]
pub(crate) struct NormalizedEncoder {
    rules: Arc<ActiveRules>,
    partition: String,
    extra: Vec<(String, String)>,
    clock: fn() -> u64,
}

impl NormalizedEncoder {
    pub(crate) fn new(config: &Config, normalization: &Normalization) -> Self {
        let extra = match config.lookup("output.fields") {
            None => Vec::new(),
            Some(extra) => extra
                .as_table()
                .expect("output.fields must be a list of key/value pairs")
                .iter()
                .map(|(key, value)| {
                    (
                        key.to_owned(),
                        value
                            .as_str()
                            .expect("output.fields values must be strings")
                            .to_owned(),
                    )
                })
                .collect(),
        };
        let partition = config
            .lookup("output.partition")
            .map_or("default", |value| {
                value.as_str().expect("output.partition must be a string")
            })
            .to_owned();
        Self {
            rules: Arc::clone(&normalization.rules),
            partition,
            extra,
            clock: unix_nanos_now,
        }
    }

    fn builtin(&self, record: Record, received: u64) -> otlp::ResourceLogs {
        // No operator mapping is needed in the common startup path.
        // Transfer the decoder's owned strings directly to the OTLP record.
        if self.extra.is_empty() && row::has_typed_fields(&record) {
            return row::unruled(record, &self.partition, received);
        }
        let serde_json::Value::Object(fields) = self.rule_input(&record).to_value() else {
            unreachable!("rule_input always returns an object")
        };
        row::resource_logs(&fields, self.transport_addr(&record), received)
    }

    fn transport_addr<'a>(&'a self, record: &'a Record) -> Option<(&'a str, &'a str)> {
        record
            .remote_addr
            .as_deref()
            .map(|addr| (self.partition.as_str(), addr))
    }

    /// Build the in-memory fields that operator-authored Zen rules read.
    fn rule_input(&self, record: &Record) -> Variable {
        let fields = Variable::empty_object();
        let Variable::Object(map) = &fields else {
            unreachable!("an empty object is an object")
        };
        let mut map = map.borrow_mut();
        let string = |text: &str| Variable::String(Variable::key(text));
        map.insert(Variable::key("version"), string("1.1"));
        let host = if record.hostname.is_empty() {
            "unknown"
        } else {
            &record.hostname
        };
        map.insert(Variable::key("host"), string(host));
        map.insert(
            Variable::key("short_message"),
            string(record.msg.as_deref().unwrap_or("-")),
        );
        map.insert(Variable::key("timestamp"), float(record.ts));
        if let Some(severity) = record.severity {
            map.insert(Variable::key("level"), number(u64::from(severity)));
        }
        if let Some(full_msg) = &record.full_msg {
            map.insert(Variable::key("full_message"), string(full_msg));
        }
        if let Some(appname) = &record.appname {
            map.insert(Variable::key("application_name"), string(appname));
        }
        if let Some(procid) = &record.procid {
            map.insert(Variable::key("process_id"), string(procid));
        }
        for sd in record.sd.iter().flatten() {
            if let Some(sd_id) = &sd.sd_id {
                map.insert(Variable::key("sd_id"), string(sd_id));
            }
            for (name, value) in &sd.pairs {
                let value = match value {
                    SDValue::String(value) => string(value),
                    SDValue::Bool(value) => Variable::Bool(*value),
                    SDValue::F64(value) => float(*value),
                    SDValue::I64(value) => number(*value),
                    SDValue::U64(value) => number(*value),
                    SDValue::Null => Variable::Null,
                };
                // RFC 5424 structured data is namespaced. Preserve the
                // same separation when a decoder supplies an unprefixed key.
                let name = if name.starts_with('_') {
                    Variable::key(name)
                } else {
                    Variable::key(&format!("_{name}"))
                };
                map.insert(name, value);
            }
        }
        for (name, value) in &self.extra {
            map.insert(Variable::key(name), string(value));
        }
        // Transport provenance takes precedence over structured data and extras.
        match &record.remote_addr {
            Some(addr) => {
                let addr = format!("{}:{addr}", self.partition);
                map.insert(Variable::key("_remote_addr"), string(&addr));
            }
            None => {
                map.remove_str("_remote_addr");
            }
        }
        drop(map);
        fields
    }
}

impl Encoder for NormalizedEncoder {
    fn encode(&self, record: Record) -> Result<Vec<u8>, &'static str> {
        let received = (self.clock)();
        let current = self.rules.current();
        let digest = current
            .as_deref()
            .map_or("", |bundle| bundle.digest.as_str());
        let resource = if let Some(bundle) = current.as_ref()
            && !bundle.rules.is_empty()
        {
            let input = self.rule_input(&record);
            match bundle.rules.normalize(input) {
                Ok(result) => match result.to_value() {
                    serde_json::Value::Object(fields) => {
                        row::resource_logs(&fields, self.transport_addr(&record), received)
                    }
                    _ => self.builtin(record, received),
                },
                Err(error) => {
                    report_rule_failure(&error);
                    self.builtin(record, received)
                }
            }
        } else {
            self.builtin(record, received)
        };
        let request = otlp::ExportLogsServiceRequest {
            resource_logs: vec![resource],
        };
        frame::encode(digest, &request)
    }
}

fn unix_nanos_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| u64::try_from(elapsed.as_nanos()).ok())
        .unwrap_or_default()
}

/// Says that a rule is failing, at most once every ten seconds: a broken rule
/// fails for every record.
fn report_rule_failure(error: &serviceradar_zen_normalize::Error) {
    static LAST_REPORT: AtomicU64 = AtomicU64::new(0);
    let now = unix_nanos_now() / 1_000_000_000;
    let last = LAST_REPORT.load(Ordering::Relaxed);
    if now >= last.saturating_add(10)
        && LAST_REPORT
            .compare_exchange(last, now, Ordering::Relaxed, Ordering::Relaxed)
            .is_ok()
    {
        log::warn!("Storing syslog records without normalization: {error}");
    }
}
