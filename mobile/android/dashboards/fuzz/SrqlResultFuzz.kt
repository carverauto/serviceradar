package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException

/** Bytes are refused as a whole, or decode to rows whose every number can be read. */
object SrqlResultFuzz {
    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        val result =
            try {
                SrqlResult.decode(data)
            } catch (_: ApiException.Unexpected) {
                return
            }
        check(result.columns.distinct() == result.columns) { result.columns }
        check(result.next != "")
        for (row in result.rows) {
            row.values.filterIsInstance<Cell.Number>().forEach { check(!it.value.isNaN()) }
        }
    }
}
