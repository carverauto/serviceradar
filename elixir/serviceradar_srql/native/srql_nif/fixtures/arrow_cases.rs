//! The synthetic tables of //contracts/mobile/arrow. Every name, place and
//! number here is invented.

use serde_json::{json, Value};

pub struct Case {
    pub name: &'static str,
    /// Column name and the Arrow type a reader must find.
    pub columns: Vec<(&'static str, &'static str)>,
    pub float64_columns: Vec<&'static str>,
    /// Cells as the encoder gets them, in column order.
    pub input: Vec<Vec<Value>>,
    /// Cells a reader must return.
    pub expected: Vec<Vec<Value>>,
}

impl Case {
    fn new(
        name: &'static str,
        columns: Vec<(&'static str, &'static str)>,
        float64_columns: Vec<&'static str>,
        rows: Vec<Vec<Value>>,
    ) -> Self {
        Case {
            name,
            columns,
            float64_columns,
            input: rows.clone(),
            expected: rows,
        }
    }

    pub fn column_names(&self) -> Vec<String> {
        self.columns
            .iter()
            .map(|(name, _)| name.to_string())
            .collect()
    }

    pub fn float64_columns(&self) -> Vec<String> {
        self.float64_columns
            .iter()
            .map(|name| name.to_string())
            .collect()
    }

    pub fn rows_json(&self) -> String {
        let rows = self
            .input
            .iter()
            .map(|cells| {
                self.column_names()
                    .into_iter()
                    .zip(cells.iter().cloned())
                    .collect::<serde_json::Map<_, _>>()
                    .into()
            })
            .collect::<Vec<Value>>();
        Value::from(rows).to_string()
    }
}

pub fn all() -> Vec<Case> {
    vec![
        types_with_nulls(),
        zero_rows(),
        unicode_text(),
        decimal_text(),
        sites_200(),
    ]
}

// Ten rows, so the null and boolean bitmaps are longer than one byte. "nothing"
// is null in every row, and "" is not null.
fn types_with_nulls() -> Case {
    let all_null = || vec![Value::Null; 5];
    Case::new(
        "types_with_nulls",
        vec![
            ("active", "Boolean"),
            ("count", "Int64"),
            ("ratio", "Float64"),
            ("name", "Utf8"),
            ("nothing", "Utf8"),
        ],
        vec![],
        vec![
            all_null(),
            vec![
                json!(true),
                json!(0),
                json!(0.5),
                json!("SITE01"),
                json!(null),
            ],
            vec![
                json!(false),
                json!(-1),
                json!(-0.25),
                json!(""),
                json!(null),
            ],
            vec![
                json!(null),
                json!(i64::MAX),
                json!(null),
                json!("host01.example.com"),
                json!(null),
            ],
            vec![
                json!(true),
                json!(null),
                json!(1.0e-7),
                json!(null),
                json!(null),
            ],
            vec![
                json!(null),
                json!(i64::MIN),
                json!(3.0),
                json!("192.0.2.10"),
                json!(null),
            ],
            // Changes when a reader goes through a 64-bit float.
            vec![
                json!(true),
                json!(9_007_199_254_740_993_i64),
                json!(null),
                json!("a"),
                json!(null),
            ],
            all_null(),
            vec![
                json!(false),
                json!(null),
                json!(1.5e20),
                json!(""),
                json!(null),
            ],
            vec![
                json!(true),
                json!(7),
                json!(-0.0),
                json!("last"),
                json!(null),
            ],
        ],
    )
}

fn zero_rows() -> Case {
    Case::new(
        "zero_rows",
        vec![
            ("longitude", "Float64"),
            ("latitude", "Float64"),
            ("name", "Utf8"),
        ],
        vec!["longitude", "latitude"],
        vec![],
    )
}

// Two, three and four byte characters, a combining mark, right-to-left text,
// and characters that JSON escapes.
fn unicode_text() -> Case {
    let texts = [
        "Zürich",
        "東京",
        "Ελλάδα",
        "מרכז",
        "𝄞 clef",
        "e\u{301}",
        "a \"quoted\" \\ name",
        "two\nlines\tand a tab",
    ];
    Case::new(
        "unicode_text",
        vec![("id", "Int64"), ("label", "Utf8")],
        vec![],
        texts
            .iter()
            .enumerate()
            .map(|(id, text)| vec![json!(id), json!(text)])
            .collect(),
    )
}

// The database returns decimals as text, and one column can mix both.
fn decimal_text() -> Case {
    let columns = vec![
        ("name", "Utf8"),
        ("longitude", "Float64"),
        ("latitude", "Float64"),
        ("load", "Float64"),
        ("version", "Utf8"),
    ];
    let input = vec![
        vec![
            json!("SITE01"),
            json!("-12.50"),
            json!("40.250"),
            json!("12.50"),
            json!("1.50"),
        ],
        vec![
            json!("SITE02"),
            json!(8),
            json!(-33.75),
            json!(3),
            json!("2.00"),
        ],
        vec![
            json!("SITE03"),
            json!("0"),
            json!("0.0"),
            json!("n/a"),
            json!(null),
        ],
        vec![
            json!("SITE04"),
            json!("179.5"),
            json!("-89.5"),
            json!(null),
            json!("10"),
        ],
    ];
    let expected = vec![
        vec![
            json!("SITE01"),
            json!(-12.5),
            json!(40.25),
            json!(12.5),
            json!("1.50"),
        ],
        vec![
            json!("SITE02"),
            json!(8.0),
            json!(-33.75),
            json!(3.0),
            json!("2.00"),
        ],
        vec![
            json!("SITE03"),
            json!(0.0),
            json!(0.0),
            json!(null),
            json!(null),
        ],
        vec![
            json!("SITE04"),
            json!(179.5),
            json!(-89.5),
            json!(null),
            json!("10"),
        ],
    ];
    Case {
        name: "decimal_text",
        columns,
        float64_columns: vec!["longitude", "latitude", "load"],
        input,
        expected,
    }
}

// A map layer: a grid of 200 points with some values missing.
fn sites_200() -> Case {
    let statuses = ["up", "down", "degraded"];
    let or_null = |present: bool, value: Value| if present { value } else { Value::Null };
    let rows = (0..200_u32)
        .map(|i| {
            vec![
                json!(format!("SITE{:03}", i + 1)),
                json!(-120.0 + 2.5 * f64::from(i % 20)),
                json!(30.0 + 1.25 * f64::from(i / 20)),
                or_null(i % 11 != 5, json!(statuses[i as usize % 3])),
                or_null(i % 7 != 3, json!(f64::from(i * 3))),
                or_null(i % 13 != 0, json!(i % 2 == 0)),
                json!(1_700_000_000_000_i64 + i64::from(i)),
            ]
        })
        .collect();
    Case::new(
        "sites_200",
        vec![
            ("name", "Utf8"),
            ("longitude", "Float64"),
            ("latitude", "Float64"),
            ("status", "Utf8"),
            ("ap_count", "Float64"),
            ("active", "Boolean"),
            ("seen_ms", "Int64"),
        ],
        vec!["longitude", "latitude", "ap_count"],
        rows,
    )
}
