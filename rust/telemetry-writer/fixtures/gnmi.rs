// Licensed under the Apache License, Version 2.0

//! Synthetic fields for the independent OTLP encoder used in projection tests and benchmarks.
use serde_json::{Value, json};

pub const SUBJECT: &str = "events.ocsf.gnmi.v1";

pub fn event(class: i32, category: i32, activity: i32, provider: &str) -> Value {
    json!({
        "id": "019ca010-d000-7000-8000-000000000123",
        "time": 1_772_345_678_901_i64,
        "class_uid": class, "category_uid": category,
        "activity_id": activity, "type_uid": class * 100 + activity,
        "severity_id": 3, "severity": "Medium", "status_id": 2, "status": "Failure",
        "log_name": SUBJECT, "log_provider": provider, "source": "gnmi",
        "metadata": {"version": "1.7.0", "product": {"name": "synthetic-collector"}},
        "device": {"uid": "sr:example-router", "name": "router.example.org"},
        "observables": [
            {"name": "interface", "type_id": 1, "value": "Ethernet1/1"},
            {"name": "dst_endpoint.ip", "type_id": 2, "value": "192.0.2.61"}
        ],
        "unmapped": {"state": "DOWN", "attributes": {"interface": "Ethernet1/1"}}
    })
}
