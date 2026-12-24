//! Writes <name>.arrow and <name>.json for every case into the directory given
//! as the only argument.

#[path = "arrow_cases.rs"]
mod arrow_cases;
#[path = "../src/arrow_rows.rs"]
mod arrow_rows;

use arrow_cases::Case;
use serde_json::{json, Value};
use std::error::Error;
use std::path::PathBuf;

fn main() -> Result<(), Box<dyn Error>> {
    let dir = PathBuf::from(std::env::args().nth(1).ok_or("missing output directory")?);
    for case in arrow_cases::all() {
        let bytes = arrow_rows::encode(
            &case.column_names(),
            &case.float64_columns(),
            &case.rows_json(),
        )?;
        std::fs::write(dir.join(format!("{}.arrow", case.name)), bytes)?;
        std::fs::write(dir.join(format!("{}.json", case.name)), description(&case))?;
    }
    Ok(())
}

// One column and one row per line, so a change is readable in a diff.
fn description(case: &Case) -> String {
    let columns = case
        .columns
        .iter()
        .map(|(name, kind)| json!({"name": name, "type": kind}).to_string())
        .collect::<Vec<_>>();
    let rows = case
        .expected
        .iter()
        .map(|cells| Value::from(cells.clone()).to_string())
        .collect::<Vec<_>>();
    format!(
        "{{\"columns\":[\n{}\n],\n\"rows\":[\n{}\n]}}\n",
        columns.join(",\n"),
        rows.join(",\n")
    )
}
