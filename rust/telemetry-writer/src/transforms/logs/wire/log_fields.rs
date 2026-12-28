// Licensed under the Apache License, Version 2.0

//! Select the producer's nesting contract once per log export request.

use super::otlp_kv::{DisplayMode, write_body_field};
use super::otlp_maps::write_kv_fields_mode;
use super::{AnyValueField, WireError, last_any_value, write_any_value_body};

#[derive(Clone, Copy)]
pub(crate) struct LogFields(DisplayMode);

impl LogFields {
    pub(crate) fn for_subject(subject: &str) -> Self {
        Self(
            if crate::transforms::events::collector::binary_log(subject) {
                DisplayMode::Collector
            } else {
                DisplayMode::Ordinary
            },
        )
    }

    pub(crate) fn attributes(
        self,
        bytes: &[u8],
        field: u32,
        skip: Option<&str>,
        extra: Option<(&str, &str)>,
        dst: &mut String,
    ) -> Result<usize, WireError> {
        write_kv_fields_mode(bytes, field, skip, extra, dst, 0, self.0)
    }

    pub(crate) fn body(self, bytes: &[u8], dst: &mut String) -> Result<bool, WireError> {
        if self.0 == DisplayMode::Ordinary {
            return write_any_value_body(bytes, dst);
        }
        let Some(value): Option<AnyValueField<'_>> = last_any_value(bytes)? else {
            return Ok(false);
        };
        write_body_field(value, dst, self.0)?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transforms::logs::{tests::pb, wire};

    fn nested(levels: u8, leaf: &str) -> Vec<u8> {
        let mut value = Vec::new();
        pb::str(1, leaf, &mut value);
        for _ in 0..levels {
            let mut array = Vec::new();
            pb::bytes(1, &value, &mut array);
            value.clear();
            pb::bytes(5, &array, &mut value);
        }
        value
    }

    #[test]
    fn collector_body_and_attribute_depth_is_scoped_to_the_subject() {
        let mut s = String::new();
        let value = nested(31, "leaf");
        let mut attrs = Vec::new();
        pb::bytes(6, &pb::kv("key", &value), &mut attrs);
        for subject in ["logs.otel.plugin", "logs.v1.b007.otel.addon"] {
            let fields = LogFields::for_subject(subject);
            s.clear();
            assert!(fields.body(&value, &mut s).unwrap());
            assert!(s.contains("leaf"));
            s.clear();
            fields.attributes(&attrs, 6, None, None, &mut s).unwrap();
            assert!(s.contains("leaf"));
            s.clear();
            assert!(fields.body(&nested(32, "leaf"), &mut s).is_err());
        }
        let ordinary = LogFields::for_subject("logs.otel.example");
        s.clear();
        assert!(ordinary.body(&value, &mut s).unwrap());
        assert!(s.contains("null"));
        assert!(!s.contains("leaf"));
        s.clear();
        ordinary.attributes(&attrs, 6, None, None, &mut s).unwrap();
        assert!(s.contains("null"));
        assert!(!s.contains("leaf"));
    }

    #[test]
    fn metric_identity_keeps_the_original_depth_sixteen_cutoff() {
        fn canonical(levels: u8, leaf: &str) -> Vec<u8> {
            let mut list = Vec::new();
            pb::bytes(1, &pb::kv("key", &nested(levels, leaf)), &mut list);
            let mut bytes = Vec::new();
            wire::write_sorted_kv_fields_canonical(&list, 1, &mut bytes).unwrap();
            bytes
        }
        assert_ne!(canonical(15, "a"), canonical(15, "b"));
        assert_eq!(canonical(16, "a"), canonical(16, "b"));
        assert_eq!(canonical(16, "a"), canonical(36, "b"));
    }
}
