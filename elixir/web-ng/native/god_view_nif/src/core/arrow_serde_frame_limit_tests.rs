//! What one FieldSurvey frame may decode to.

use std::sync::Arc;

use arrow_array::{
    builder::{Float64Builder, ListBuilder},
    ArrayRef, Float64Array, Int32Array, Int64Array, RecordBatch, StringArray,
};
use arrow_ipc::{reader::read_footer_length, root_as_footer, writer::FileWriter};
use arrow_schema::{DataType, Field, Schema};

use super::arrow_serde::{decode_fieldsurvey_pose_payload, decode_fieldsurvey_spectrum_payload};

fn required(name: &str, data_type: DataType) -> Field {
    Field::new(name, data_type, false)
}

fn pose_batch(rows: usize) -> RecordBatch {
    let mut fields = vec![
        required("scanner_device_id", DataType::Utf8),
        required("captured_at_unix_nanos", DataType::Int64),
    ];
    let mut columns: Vec<ArrayRef> = vec![
        Arc::new(StringArray::from(vec!["scanner-1"; rows])),
        Arc::new(Int64Array::from(vec![1; rows])),
    ];
    for name in ["x", "y", "z", "qx", "qy", "qz", "qw"] {
        fields.push(required(name, DataType::Float64));
        columns.push(Arc::new(Float64Array::from(vec![0.0; rows])));
    }
    RecordBatch::try_new(Arc::new(Schema::new(fields)), columns).unwrap()
}

fn spectrum_batch(bins: usize) -> RecordBatch {
    let mut fields: Vec<Field> = ["sidekick_id", "sdr_id", "device_kind"]
        .into_iter()
        .map(|name| required(name, DataType::Utf8))
        .collect();
    let mut columns: Vec<ArrayRef> = (0..3)
        .map(|_| Arc::new(StringArray::from(vec!["sdr"])) as ArrayRef)
        .collect();
    for name in [
        "sweep_id",
        "started_at_unix_nanos",
        "captured_at_unix_nanos",
        "start_frequency_hz",
        "stop_frequency_hz",
    ] {
        fields.push(required(name, DataType::Int64));
        columns.push(Arc::new(Int64Array::from(vec![1])));
    }
    fields.push(required("bin_width_hz", DataType::Float64));
    columns.push(Arc::new(Float64Array::from(vec![1.0])));
    fields.push(required("sample_count", DataType::Int32));
    columns.push(Arc::new(Int32Array::from(vec![1])));

    let mut power_bins = ListBuilder::new(Float64Builder::new());
    power_bins.values().append_slice(&vec![-70.0; bins]);
    power_bins.append(true);
    let item = Arc::new(Field::new("item", DataType::Float64, true));
    fields.push(required("power_bins_dbm", DataType::List(item)));
    columns.push(Arc::new(power_bins.finish()));

    RecordBatch::try_new(Arc::new(Schema::new(fields)), columns).unwrap()
}

/// Writes `first` and then `rest` copies of `other` as one Arrow file.
fn encode_file(first: &RecordBatch, other: &RecordBatch, rest: usize) -> Vec<u8> {
    let mut payload = Vec::new();
    let mut writer = FileWriter::try_new(&mut payload, &first.schema()).unwrap();
    writer.write(first).unwrap();
    for _ in 0..rest {
        writer.write(other).unwrap();
    }
    writer.finish().unwrap();
    drop(writer);
    payload
}

/// Points every batch entry of the footer at the first batch.
fn repeat_first_batch(payload: &mut [u8]) {
    let trailer = payload.len() - 10;
    let footer_len = read_footer_length(payload[trailer..].try_into().unwrap()).unwrap();
    let footer_start = trailer - footer_len;
    let footer = payload[footer_start..trailer].to_vec();

    let blocks = root_as_footer(&footer).unwrap().recordBatches().unwrap();
    let first = blocks.get(0).0;
    let entries_start = footer
        .windows(first.len())
        .position(|window| window == first)
        .unwrap();
    let entries = &mut payload[footer_start + entries_start..][..blocks.len() * first.len()];

    for entry in entries.chunks_exact_mut(first.len()) {
        entry.copy_from_slice(&first);
    }
}

#[test]
fn decodes_every_batch_of_a_file() {
    let payload = encode_file(&pose_batch(1_000), &pose_batch(1), 200);

    let rows = decode_fieldsurvey_pose_payload(&payload).unwrap();

    assert_eq!(rows.len(), 1_200);
}

#[test]
fn refuses_a_file_that_repeats_one_batch_past_the_row_limit() {
    let mut payload = encode_file(&pose_batch(1_000), &pose_batch(1), 200);
    repeat_first_batch(&mut payload);

    let result = decode_fieldsurvey_pose_payload(&payload);

    assert!(matches!(result, Err(rustler::Error::BadArg)));
}

#[test]
fn refuses_a_file_that_repeats_one_batch_past_the_size_limit() {
    let mut payload = encode_file(&spectrum_batch(100_000), &spectrum_batch(1), 100);
    repeat_first_batch(&mut payload);

    let result = decode_fieldsurvey_spectrum_payload(&payload);

    assert!(matches!(result, Err(rustler::Error::BadArg)));
}
