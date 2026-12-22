package com.serviceradar.mobile.core

/** Every value of the table, by column. A null value is null. */
fun ArrowTable.cells(): Map<String, List<Any?>> =
    columns.mapValues { (name, _) -> List(rowCount) { row -> value(name, row) } }
