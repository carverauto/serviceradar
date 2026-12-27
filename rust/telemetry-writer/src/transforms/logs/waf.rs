use crate::transforms::candidates::{node_field, string_field};
use serviceradar_rule_index::Node;

pub(super) fn project<'a>(
    attrs: Node<'a>,
    unmapped: &mut String,
    metadata: &mut String,
    src: &mut String,
    observables: &mut String,
) -> Option<&'a str> {
    let mut client = None;
    let mut rule = None;
    let mut path = None;
    let mut source = None;
    let mut request = None;
    unmapped.pop();
    unmapped.push_str(r#","waf":{"#);
    let mut emit = |key: &str, value: Node<'a>| {
        node_field(unmapped, key, value);
        match key {
            "client_ip" => client = Some(value),
            "rule_id" => rule = Some(value),
            "request_path" => path = Some(value),
            "source" => source = Some(value),
            "request_id" => request = Some(value),
            _ => {}
        }
    };
    let nested = attrs.get("waf");
    attrs.for_each_field(|key, value| {
        if let Some(name) = key.strip_prefix("waf.") {
            emit(
                name,
                if value.is_null() {
                    nested.and_then(|obj| obj.get(name)).unwrap_or(value)
                } else {
                    value
                },
            );
        }
    });
    if let Some(obj) = nested {
        obj.for_each_field(|name, value| {
            let mut present = false;
            attrs.for_each_field(|key, _| present |= key.strip_prefix("waf.") == Some(name));
            if !present {
                emit(name, value);
            }
        });
    }
    unmapped.push_str("}}");
    let ip = client.and_then(Node::as_str);
    src.clear();
    src.push('{');
    if let Some(ip) = ip {
        string_field(src, "ip", ip);
    }
    src.push('}');

    observables.clear();
    observables.push('[');
    let populated = |v: &Node<'_>| !v.is_null() && v.as_str() != Some("");
    for (value, kind, id) in [
        (client, "IP Address", "2"),
        (rule, "WAF Rule ID", "99"),
        (path, "URL Path", "99"),
    ] {
        if let Some(name) = value.filter(populated) {
            if observables.len() > 1 {
                observables.push(',');
            }
            observables.push('{');
            node_field(observables, "name", name);
            string_field(observables, "type", kind);
            observables.push_str(r#","type_id":"#);
            observables.push_str(id);
            observables.push('}');
        }
    }
    observables.push(']');
    if !metadata.ends_with('{') {
        metadata.push(',');
    }
    metadata.push_str(r#""security_signal":{"kind":"waf""#);
    for (key, value) in [
        (
            "source",
            source.or_else(|| attrs.get("security.signal.source")),
        ),
        ("request_id", request),
    ] {
        if let Some(value) = value.filter(populated) {
            node_field(metadata, key, value);
        }
    }
    metadata.push('}');
    ip
}
