#[path = "../fixtures/arrow_cases.rs"]
mod arrow_cases;
#[path = "../src/arrow_rows.rs"]
mod arrow_rows;

use arrow_array::{Array, BooleanArray, Float64Array, Int64Array, RecordBatch, StringArray};
use arrow_ipc::reader::FileReader;
use arrow_schema::DataType;
use serde_json::{json, Value};
use std::io::Cursor;

type Table = (Vec<(String, String)>, Vec<Vec<Value>>);

fn cell(batch: &RecordBatch, column: usize, row: usize) -> Value {
    let array = batch.column(column);
    if array.is_null(row) {
        return Value::Null;
    }
    let any = array.as_any();
    match array.data_type() {
        DataType::Boolean => json!(any.downcast_ref::<BooleanArray>().unwrap().value(row)),
        DataType::Int64 => json!(any.downcast_ref::<Int64Array>().unwrap().value(row)),
        DataType::Float64 => json!(any.downcast_ref::<Float64Array>().unwrap().value(row)),
        DataType::Utf8 => json!(any.downcast_ref::<StringArray>().unwrap().value(row)),
        other => panic!("type {other} is not in the contract"),
    }
}

/// Columns and rows of a file, read with the Arrow library's own reader.
fn read(bytes: Vec<u8>) -> Table {
    let reader = FileReader::try_new(Cursor::new(bytes), None).expect("an Arrow file");
    let schema = reader.schema();
    let columns = schema
        .fields()
        .iter()
        .map(|field| {
            assert!(field.is_nullable(), "{} must be nullable", field.name());
            (field.name().clone(), field.data_type().to_string())
        })
        .collect();
    let batches = reader.collect::<Result<Vec<_>, _>>().expect("readable");
    assert_eq!(batches.len(), 1, "one record batch");
    let batch = &batches[0];
    let rows = (0..batch.num_rows())
        .map(|row| {
            (0..batch.num_columns())
                .map(|c| cell(batch, c, row))
                .collect()
        })
        .collect();
    (columns, rows)
}

fn encode(columns: &[&str], float64_columns: &[&str], rows: Value) -> Table {
    let owned = |names: &[&str]| names.iter().map(|n| n.to_string()).collect::<Vec<_>>();
    read(arrow_rows::encode(&owned(columns), &owned(float64_columns), &rows.to_string()).unwrap())
}

#[test]
fn every_shared_case_reads_back_as_its_description() {
    for case in arrow_cases::all() {
        let bytes = arrow_rows::encode(
            &case.column_names(),
            &case.float64_columns(),
            &case.rows_json(),
        )
        .unwrap();
        let (columns, rows) = read(bytes);
        let expected = case
            .columns
            .iter()
            .map(|(name, kind)| (name.to_string(), kind.to_string()))
            .collect::<Vec<_>>();
        assert_eq!(columns, expected, "{}", case.name);
        assert_eq!(rows, case.expected, "{}", case.name);
    }
}

#[test]
fn text_that_is_no_finite_number_becomes_null_in_a_float64_column() {
    let texts = ["NaN", "inf", "-infinity", "1e999", "", "12,5", " 7.5 "];
    let rows = texts.iter().map(|t| json!({ "size": t })).collect();
    let (columns, rows) = encode(&["size"], &["size"], rows);

    assert_eq!(columns[0].1, "Float64");
    let cells = rows.into_iter().flatten().collect::<Vec<_>>();
    let mut expected = vec![Value::Null; 6];
    expected.push(json!(7.5));
    assert_eq!(cells, expected);
}

// The web's frames use this path; their column types must stay as they are.
#[test]
fn without_a_stated_type_the_values_decide() {
    let (columns, rows) = encode(
        &["decimal", "int_float", "bool_int", "nested", "absent"],
        &[],
        json!([
            {"decimal": "12.50", "int_float": 1, "bool_int": true, "nested": {"a": [1]}},
            {"decimal": "3", "int_float": 0.5, "bool_int": 2, "nested": null}
        ]),
    );
    let types = columns.iter().map(|(_, t)| t.as_str()).collect::<Vec<_>>();
    assert_eq!(types, ["Utf8", "Float64", "Utf8", "Utf8", "Utf8"]);
    assert_eq!(
        rows,
        [
            [
                json!("12.50"),
                json!(1.0),
                json!("true"),
                json!("{\"a\":[1]}"),
                json!(null)
            ],
            [json!("3"), json!(0.5), json!("2"), json!(null), json!(null)],
        ]
    );
}
