package com.serviceradar.mobile.core

/** Every value of the table, by column. A null value is null. */
fun ArrowTable.cells(): Map<String, List<Any?>> = columns.mapValues { (_, column) ->
    List(rowCount) { row ->
        if (column.isNull(row)) {
            null
        } else {
            when (column) {
                is ArrowColumn.Bool -> column[row]
                is ArrowColumn.Int64 -> column[row]
                is ArrowColumn.Float64 -> column[row]
                is ArrowColumn.Utf8 -> column[row]
            }
        }
    }
}
