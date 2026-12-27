// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Mapping from a table's StarRocks push order onto its CNPG `COPY` columns.

use serviceradar_cnpg_copy::PgColumnType;

use crate::tables::TableId;

/// Where one pushed value goes, with its StarRocks column index.
pub(super) enum Slot {
    Skip,
    Csv(usize),
    NdJson(usize),
    Cnpg(usize, PgColumnType),
}

/// Per-StarRocks-column CNPG target: `None` when the CNPG table lacks the column.
pub(super) struct CnpgPlan {
    pub(super) targets: Vec<Option<PgColumnType>>,
    pub(super) field_count: i16,
    pub(super) discard: bool,
}

impl CnpgPlan {
    pub(super) fn for_table(table: TableId, columns: &[&str]) -> Self {
        let Some(spec) = table.cnpg_copy_spec() else {
            return Self {
                targets: vec![None; columns.len()],
                field_count: 0,
                discard: true,
            };
        };
        let mut targets = vec![None; columns.len()];
        let mut next = 0usize;
        for col in &spec.columns {
            let pos = columns[next..]
                .iter()
                .position(|c| *c == col.name)
                .map(|p| p + next);
            let pos = pos.unwrap_or_else(|| {
                panic!(
                    "CNPG column {}.{} is not an in-order StarRocks column",
                    spec.table, col.name
                )
            });
            targets[pos] = Some(col.pg_type);
            next = pos + 1;
        }
        let field_count = i16::try_from(spec.columns.len()).expect("CNPG column count fits i16");
        Self {
            targets,
            field_count,
            discard: false,
        }
    }
}
