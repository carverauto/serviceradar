//! Which FieldSurvey frames are decoded, and how much one may decode to.

use std::sync::Arc;

use arrow_array::{
    builder::{Float64Builder, ListBuilder},
    new_null_array,
    types::Int32Type,
    Array, ArrayRef, DictionaryArray, Float64Array, Int32Array, Int64Array, RecordBatch,
    StringArray, StructArray,
};
use arrow_ipc::writer::{FileWriter, StreamWriter};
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

fn with_column(batch: &RecordBatch, name: &str, column: ArrayRef) -> RecordBatch {
    let mut fields = batch.schema().fields().to_vec();
    fields.push(Arc::new(Field::new(name, column.data_type().clone(), true)));
    let mut columns = batch.columns().to_vec();
    columns.push(column);
    RecordBatch::try_new(Arc::new(Schema::new(fields)), columns).unwrap()
}

fn encode_stream(batches: &[&RecordBatch]) -> Vec<u8> {
    let mut payload = Vec::new();
    let mut writer = StreamWriter::try_new(&mut payload, &batches[0].schema()).unwrap();
    for batch in batches {
        writer.write(batch).unwrap();
    }
    writer.finish().unwrap();
    drop(writer);
    payload
}

#[test]
fn decodes_a_stream_up_to_the_row_limit_and_refuses_one_row_more() {
    let half = pose_batch(65_536);

    let rows = decode_fieldsurvey_pose_payload(&encode_stream(&[&half, &half])).unwrap();
    assert_eq!(rows.len(), 131_072);

    let result = decode_fieldsurvey_pose_payload(&encode_stream(&[&half, &half, &pose_batch(1)]));
    assert!(matches!(result, Err(rustler::Error::BadArg)));
}

#[test]
fn refuses_a_stream_over_the_size_limit() {
    let small = spectrum_batch(10);
    let rows = decode_fieldsurvey_spectrum_payload(&encode_stream(&[&small; 9])).unwrap();
    assert_eq!(rows.len(), 9);
    assert!(rows.iter().all(|row| row.power_bins_dbm.len() == 10));

    // Nine batches of 8 MB of bins are past 64 MiB. Only the bin count differs from above.
    let large = spectrum_batch(1_000_000);
    let result = decode_fieldsurvey_spectrum_payload(&encode_stream(&[&large; 9]));
    assert!(matches!(result, Err(rustler::Error::BadArg)));
}

#[test]
fn refuses_the_arrow_file_format() {
    let batch = pose_batch(1);
    let mut payload = Vec::new();
    let mut writer = FileWriter::try_new(&mut payload, &batch.schema()).unwrap();
    writer.write(&batch).unwrap();
    writer.finish().unwrap();
    drop(writer);

    let result = decode_fieldsurvey_pose_payload(&payload);

    assert!(matches!(result, Err(rustler::Error::BadArg)));
}

fn with_extra_columns(batch: &RecordBatch, extra: usize) -> RecordBatch {
    (0..extra).fold(batch.clone(), |wider, index| {
        let column: ArrayRef = Arc::new(Float64Array::from(vec![0.0; batch.num_rows()]));
        with_column(&wider, &format!("extra_{index}"), column)
    })
}

#[test]
fn decodes_a_stream_up_to_the_field_limit_and_refuses_one_field_more() {
    let pose = pose_batch(1);
    let spare = 64 - pose.num_columns();

    let at_limit = with_extra_columns(&pose, spare);
    let rows = decode_fieldsurvey_pose_payload(&encode_stream(&[&at_limit])).unwrap();
    assert_eq!(rows.len(), 1);

    let over_limit = with_extra_columns(&pose, spare + 1);
    let result = decode_fieldsurvey_pose_payload(&encode_stream(&[&over_limit]));
    assert!(matches!(result, Err(rustler::Error::BadArg)));

    // Positive control: a small List<Struct<...>> stays under the 64-field limit and decodes.
    let small_nested: Vec<Arc<Field>> = (0..3)
        .map(|i| Arc::new(Field::new(format!("nested_{i}"), DataType::Float64, true)))
        .collect();
    let list_of_small_struct = new_null_array(
        &DataType::List(Arc::new(Field::new(
            "item",
            DataType::Struct(small_nested.into()),
            true,
        ))),
        1,
    );
    let nested_under_limit = with_column(&pose, "nested_small", list_of_small_struct);
    let rows = decode_fieldsurvey_pose_payload(&encode_stream(&[&nested_under_limit])).unwrap();
    assert_eq!(rows.len(), 1);

    // Fields nested inside a List<Struct<...>> also count toward the 64-field limit.
    let nested_fields: Vec<Arc<Field>> = (0..65)
        .map(|i| Arc::new(Field::new(format!("nested_{i}"), DataType::Float64, true)))
        .collect();
    let list_of_wide_struct = new_null_array(
        &DataType::List(Arc::new(Field::new(
            "item",
            DataType::Struct(nested_fields.into()),
            true,
        ))),
        1,
    );
    let nested_over_limit = with_column(&pose, "nested_wide", list_of_wide_struct);
    let result = decode_fieldsurvey_pose_payload(&encode_stream(&[&nested_over_limit]));
    assert!(matches!(result, Err(rustler::Error::BadArg)));
}

#[test]
fn refuses_a_stream_with_a_dictionary_column_at_any_depth() {
    let plain_list = new_null_array(
        &DataType::List(Arc::new(Field::new("item", DataType::Utf8, true))),
        1,
    );
    let ok_batch = with_column(&pose_batch(1), "extra", plain_list);
    assert_eq!(
        decode_fieldsurvey_pose_payload(&encode_stream(&[&ok_batch]))
            .unwrap()
            .len(),
        1
    );

    let labels: DictionaryArray<Int32Type> = ["label"].into_iter().collect();
    let labels: ArrayRef = Arc::new(labels);
    let label_field = Arc::new(required("label", labels.data_type().clone()));
    let nested_struct: ArrayRef = Arc::new(StructArray::from(vec![(label_field, labels.clone())]));
    let nested_list = new_null_array(
        &DataType::List(Arc::new(Field::new(
            "item",
            labels.data_type().clone(),
            true,
        ))),
        1,
    );
    let nested_map = new_null_array(
        &DataType::Map(
            Arc::new(Field::new(
                "entries",
                DataType::Struct(
                    vec![
                        Arc::new(Field::new("keys", DataType::Utf8, false)),
                        Arc::new(Field::new("values", labels.data_type().clone(), true)),
                    ]
                    .into(),
                ),
                false,
            )),
            false,
        ),
        1,
    );

    for column in [labels, nested_struct, nested_list, nested_map] {
        let batch = with_column(&pose_batch(1), "extra", column);

        let result = decode_fieldsurvey_pose_payload(&encode_stream(&[&batch]));

        assert!(matches!(result, Err(rustler::Error::BadArg)));
    }
}
