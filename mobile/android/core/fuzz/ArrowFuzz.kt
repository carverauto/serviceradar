package com.serviceradar.mobile.core

/** Bytes are refused as a whole, or every value of the table can be read. */
object ArrowFuzz {
    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        val table =
            try {
                ArrowTable.decode(data)
            } catch (_: ArrowException) {
                return
            }
        check(table.rowCount in 0..20_000 && table.columns.size <= 64)
        table.cells()
    }
}
