package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.map.MapRows

/** The bytes are not an Arrow file this app reads. The message says what is wrong or unsupported. */
class ArrowException(message: String) : Exception(message)

/** The rows of a map layer. [columns] are in file order. */
class ArrowTable internal constructor(val rowCount: Int, val columns: Map<String, ArrowColumn>) : MapRows {
    override val count: Int
        get() = rowCount

    override fun value(field: String, row: Int): Any? {
        val column = columns[field]
        if (column == null || column.isNull(row)) return null
        return when (column) {
            is ArrowColumn.Bool -> column[row]
            is ArrowColumn.Int64 -> column[row]
            is ArrowColumn.Float64 -> column[row]
            is ArrowColumn.Utf8 -> column[row]
        }
    }

    companion object {
        /** A larger file is refused. */
        const val MAX_BYTES = 32 * 1024 * 1024

        /**
         * Reads an Arrow file. The table reads its values from [file], so the bytes must not change afterwards.
         *
         * @throws ArrowException when the file is damaged, too large or uses an unsupported part of the format.
         */
        fun decode(file: ByteArray): ArrowTable = decodeArrowFile(file)
    }
}

/**
 * One value for each row, read from the file when asked for.
 *
 * Reading a null value throws [IllegalStateException], so check [isNull] first.
 */
sealed class ArrowColumn private constructor(private val rowCount: Int, private val validity: ByteRange?) {
    fun isNull(row: Int): Boolean {
        if (row !in 0 until rowCount) throw IndexOutOfBoundsException("row $row of $rowCount")
        return validity != null && !validity.bit(row)
    }

    protected fun requireValue(row: Int) = check(!isNull(row)) { "row $row is null" }

    class Bool internal constructor(rowCount: Int, validity: ByteRange?, private val values: ByteRange) :
        ArrowColumn(rowCount, validity) {
        operator fun get(row: Int): Boolean {
            requireValue(row)
            return values.bit(row)
        }
    }

    class Int64 internal constructor(rowCount: Int, validity: ByteRange?, private val values: ByteRange) :
        ArrowColumn(rowCount, validity) {
        operator fun get(row: Int): Long {
            requireValue(row)
            return values.long(row * 8L)
        }
    }

    class Float64 internal constructor(rowCount: Int, validity: ByteRange?, private val values: ByteRange) :
        ArrowColumn(rowCount, validity) {
        operator fun get(row: Int): Double {
            requireValue(row)
            return Double.fromBits(values.long(row * 8L))
        }
    }

    /** Text that is not valid UTF-8 is shown with replacement characters. */
    class Utf8 internal constructor(
        rowCount: Int,
        validity: ByteRange?,
        private val offsets: ByteRange,
        private val text: ByteRange,
    ) : ArrowColumn(rowCount, validity) {
        operator fun get(row: Int): String {
            requireValue(row)
            val start = offsets.int(row * 4L)
            val end = offsets.int(row * 4L + 4)
            return text.text(start.toLong(), end.toLong() - start)
        }
    }
}
