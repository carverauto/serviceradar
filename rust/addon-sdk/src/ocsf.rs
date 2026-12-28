// Licensed under the Apache License, Version 2.0

//! OCSF records use OTLP KeyValueList. Keep object keys, booleans, nulls and
//! integer timestamps intact, including timestamps above the f64 exact range.

use crate::pb::{TelemetryPayloadKind, TelemetryRecord};
use prost::Message;
use serde_json::{Map, Value};

pub mod common {
    tonic::include_proto!("opentelemetry.proto.common.v1");
}
use common::{AnyValue, ArrayValue, KeyValue, KeyValueList, any_value::Value as Field};

pub const CODEC_KEY: &str = "serviceradar.payload_codec";
pub const CODEC: &str = "otlp.kvlist.v1";

/// Moves the structured fields into the protobuf tree without serializing
/// strings, addresses, or nanosecond times through an intermediate text format.
pub fn ocsf_event_record(
    event_id: impl Into<String>,
    event_time_unix_nano: i64,
    observed_time_unix_nano: i64,
    fields: Map<String, Value>,
) -> TelemetryRecord {
    TelemetryRecord {
        event_id: event_id.into(),
        observed_time_unix_nano,
        event_time_unix_nano,
        payload_kind: TelemetryPayloadKind::OcsfEvent as i32,
        payload: encode(fields),
        metadata: [(CODEC_KEY.to_owned(), CODEC.to_owned())].into(),
    }
}

pub fn encode(fields: Map<String, Value>) -> Vec<u8> {
    object(fields).encode_to_vec()
}

fn object(fields: Map<String, Value>) -> KeyValueList {
    KeyValueList {
        values: fields
            .into_iter()
            .map(|(key, v)| KeyValue {
                key,
                value: Some(field(v)),
            })
            .collect(),
    }
}

fn field(value: Value) -> AnyValue {
    let value = match value {
        Value::Null => return AnyValue::default(),
        Value::Bool(v) => Field::BoolValue(v),
        Value::String(s) => Field::StringValue(s),
        Value::Number(n) if n.is_i64() => Field::IntValue(n.as_i64().unwrap()),
        // OTLP int_value is signed. Preserve large unsigned counters as
        // decimal strings instead of rounding them through a double.
        Value::Number(n) if n.is_u64() => Field::StringValue(n.to_string()),
        Value::Number(n) => Field::DoubleValue(n.as_f64().unwrap()),
        Value::Array(items) => Field::ArrayValue(ArrayValue {
            values: items.into_iter().map(field).collect(),
        }),
        Value::Object(fields) => Field::KvlistValue(object(fields)),
    };
    AnyValue { value: Some(value) }
}

/// Reads back the structured values in a native record for inspection.
pub fn decode(bytes: &[u8]) -> Result<Value, prost::DecodeError> {
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    fn fields(list: KeyValueList) -> Value {
        Value::Object(
            list.values
                .into_iter()
                .map(|kv| (kv.key, kv.value.map(value).unwrap_or(Value::Null)))
                .collect(),
        )
    }
    fn value(v: AnyValue) -> Value {
        match v.value {
            None => Value::Null,
            Some(Field::BoolValue(v)) => v.into(),
            Some(Field::StringValue(v)) => v.into(),
            Some(Field::IntValue(v)) => v.into(),
            Some(Field::DoubleValue(v)) => v.into(),
            Some(Field::ArrayValue(items)) => {
                Value::Array(items.values.into_iter().map(value).collect())
            }
            Some(Field::KvlistValue(kvs)) => fields(kvs),
            Some(Field::BytesValue(v)) => STANDARD.encode(v).into(),
        }
    }
    KeyValueList::decode(bytes).map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;
    use hegel::{TestCase, generators as gs};
    use serde_json::json;

    #[hegel::test]
    fn structured_records_retain_numeric_type_and_list_order(tc: TestCase) {
        let time = tc.draw(gs::integers::<i64>());
        let path = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(48));
        let event = json!({
            "time": time, "source": "dns.example.com",
            "query": {"answers": path, "cached": false},
            "other": [null, "", 0, {}, [], true, -0.25]
        });
        let Value::Object(fields) = event.clone() else {
            unreachable!()
        };
        let record = ocsf_event_record("example", time, time, fields);
        assert_eq!(record.metadata[CODEC_KEY], CODEC);
        assert_eq!(record.payload[0], 0x0a);
        assert_eq!(decode(&record.payload).unwrap(), event);
    }

    #[test]
    fn canonical_key_value_list_and_malformed_frame() {
        // KeyValueList.values -> key="id", AnyValue.string_value="a".
        let expected = b"\x0a\x09\x0a\x02id\x12\x03\x0a\x01a";
        assert_eq!(
            encode(Map::from_iter([("id".into(), "a".into())])),
            expected
        );
        assert!(decode(&expected[..expected.len() - 1]).is_err());
        assert!(decode(br#"{"id":"a"}"#).is_err());
    }
}
