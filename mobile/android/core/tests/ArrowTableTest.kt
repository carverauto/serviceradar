package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.ArrowTestColumn.Companion.booleans
import com.serviceradar.mobile.core.ArrowTestColumn.Companion.doubles
import com.serviceradar.mobile.core.ArrowTestColumn.Companion.longs
import com.serviceradar.mobile.core.ArrowTestColumn.Companion.offsets
import com.serviceradar.mobile.core.ArrowTestColumn.Companion.texts
import com.serviceradar.mobile.core.FlatPart.Table
import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ArrowTableTest {
    private val counts = longs("count", listOf(1, 2, 3))

    private fun decode(vararg columns: ArrowTestColumn, rows: Int = 3) =
        ArrowTable.decode(ArrowTestFile(rows, columns.toList()).write())

    private fun assertRefused(reason: String, file: ByteArray) {
        val message = assertThrows(reason, ArrowException::class.java) { ArrowTable.decode(file) }.message.orEmpty()
        assertTrue("$message does not say: $reason", reason in message)
    }

    private fun assertRefused(reason: String, vararg columns: ArrowTestColumn, rows: Int = 3) =
        assertRefused(reason, ArrowTestFile(rows, columns.toList()).write())

    @Test
    fun aColumnWithoutNullsMayHaveNoBitmap() {
        val column = counts.with(buffers = listOf(ByteArray(0), counts.buffers[1]))
        assertEquals(listOf<Any?>(1L, 2L, 3L), decode(column).cells()["count"])
        assertRefused("which values are null", column.with(nullCount = 1))
    }

    @Test
    fun aTextColumnWithoutRowsMayHaveNoOffsets() {
        val column = texts("name", emptyList()).with(buffers = List(3) { ByteArray(0) })
        assertEquals(emptyList<Any?>(), decode(column, rows = 0).cells()["name"])
    }

    @Test
    fun aMissingValueIsNeverReadAsZero() {
        val column = decode(doubles("ratio", listOf(1.5, null, 2.5))).columns["ratio"] as ArrowColumn.Float64
        assertEquals(2.5, column[2], 0.0)
        assertThrows(IllegalStateException::class.java) { column[1] }
        assertThrows(IndexOutOfBoundsException::class.java) { column[3] }
        assertThrows(IndexOutOfBoundsException::class.java) { column.isNull(-1) }
    }

    @Test
    fun saysWhichTypeIsUnsupported() {
        fun column(type: Int, table: Table) = ArrowTestColumn("x", type, table, 0, counts.buffers)
        assertRefused("column \"x\" has the type Int32", counts, column(2, Table(0 to 32, 1 to 1.toByte())))
        assertRefused("column \"x\" has the type UInt64", column(2, Table(0 to 64)))
        assertRefused("column \"x\" has the type Float32", column(3, Table(0 to 1.toShort())))
        assertRefused("column \"x\" has the type Timestamp", column(10, Table()))
        assertRefused("column \"x\" has the type List", column(12, Table()))
        assertRefused("column \"x\" has the type LargeUtf8", column(20, Table()))
        assertRefused("column \"x\" has the type type 99", column(99, Table()))
        assertRefused("column \"count\" uses a dictionary", counts.with(dictionary = Table()))
    }

    @Test
    fun saysWhichPartOfTheFormatIsUnsupported() {
        val columns = listOf(counts)
        assertRefused("compression", ArrowTestFile(3, columns, compression = Table()).write())
        assertRefused("big endian", ArrowTestFile(3, columns, endianness = 1).write())
        assertRefused("V4", ArrowTestFile(3, columns, metadataVersion = 3).write())
        assertRefused("0 record batches", ArrowTestFile(3, columns, batches = 0).write())
        assertRefused("2 record batches", ArrowTestFile(3, columns, batches = 2).write())
        assertRefused("damaged Arrow file: -1 rows", ArrowTestFile(-1, columns).write())
        assertRefused("two columns are named \"count\"", counts, counts)
        assertRefused("not an Arrow file", "{\"error\":{}}".toByteArray())
        assertRefused("not an Arrow file", ByteArray(0))
        assertRefused("not an Arrow file", "ARROW1".toByteArray())
        assertRefused("not an Arrow file", "ARROW1\u0000\u0000ARROW1".toByteArray())
    }

    @Test
    fun acceptsTheLimitsAndNothingAbove() {
        fun flags(rows: Int) = booleans("active", List(rows) { it == rows - 1 })
        val largest = decode(flags(20_000), rows = 20_000).columns["active"] as ArrowColumn.Bool
        assertTrue(largest[19_999])
        assertRefused("20001 rows", flags(20_001), rows = 20_001)

        fun columns(count: Int) = Array(count) { longs("c$it", listOf(it.toLong())) }
        assertEquals(listOf<Any?>(63L), decode(*columns(64), rows = 1).cells()["c63"])
        assertRefused("65 columns", *columns(65), rows = 1)
        assertRefused("a column name of 1025 bytes", longs("x".repeat(1025), listOf(1)), rows = 1)

        val limit = 32 * 1024 * 1024
        val padded = counts.with(buffers = listOf(counts.buffers[0], counts.buffers[1].copyOf(limit - 2048)))
        assertEquals(listOf<Any?>(1L, 2L, 3L), decode(padded).cells()["count"])
        assertRefused("${limit + 1} bytes", ByteArray(limit + 1))
    }

    /** Cut to 32 bits or added without care, some of these positions look valid. */
    @Test
    fun refusesValuesOutsideTheBatch() {
        val file = ArrowTestFile(3, listOf(counts)).write()
        // The values are 24 bytes after the 8 bytes of the bitmap.
        val entry = (0..file.size - 16).single { numberAt(file, it) == 8L && numberAt(file, it + 8) == 24L }
        val offsets = listOf(9, 32, -8, 1L shl 32, (1L shl 32) + 8, Long.MAX_VALUE, Long.MAX_VALUE - 7, Long.MIN_VALUE)
        for (offset in offsets) assertRefused("24 bytes at $offset are outside", withNumber(file, entry, offset))
        for (length in listOf(25, -24, (1L shl 32) + 24, Long.MAX_VALUE)) {
            assertRefused("$length bytes at 8 are outside", withNumber(file, entry + 8, length))
        }
    }

    @Test
    fun refusesAListOfFieldsThatEndsOutsideTheMetadata() {
        val file = ArrowTestFile(3, listOf(counts)).write()
        val numbers = ByteBuffer.wrap(file).order(ByteOrder.LITTLE_ENDIAN)
        val footer = file.size - 10 - numbers.getInt(file.size - 10)
        val table = footer + numbers.getInt(footer)
        numbers.putShort(table - numbers.getInt(table), -1)
        assertRefused("65535 bytes at", file)
    }

    private fun numberAt(file: ByteArray, index: Int) =
        ByteBuffer.wrap(file).order(ByteOrder.LITTLE_ENDIAN).getLong(index)

    private fun withNumber(file: ByteArray, index: Int, number: Long): ByteArray =
        file.copyOf().also { ByteBuffer.wrap(it).order(ByteOrder.LITTLE_ENDIAN).putLong(index, number) }

    @Test
    fun refusesTextOutsideItsBuffer() {
        val names = texts("name", listOf("SITE01", "", "SITE03"))
        for (damaged in listOf(listOf(0, 6, 5, 12), listOf(-1, 6, 6, 12), listOf(0, 6, 6, 13), listOf(0, 6, 6, -1))) {
            val buffers = listOf(names.buffers[0], offsets(damaged), names.buffers[2])
            assertRefused("text offset of column \"name\"", names.with(buffers = buffers))
        }
    }

    @Test
    fun refusesColumnsWithTooFewValues() {
        val names = texts("name", listOf("SITE01", "", "SITE03"))
        val flags = booleans("active", List(9) { true })
        fun shorter(column: ArrowTestColumn, buffer: Int) = column.with(
            buffers = column.buffers.mapIndexed { i, bytes ->
                if (i ==
                    buffer
                ) {
                    bytes.copyOf(bytes.size - 1)
                } else {
                    bytes
                }
            },
        )
        assertRefused("23 bytes instead of 24", shorter(counts, 1))
        assertRefused("15 bytes instead of 16", shorter(names, 1))
        assertRefused("1 bytes instead of 2", shorter(flags, 1), rows = 9)
        assertRefused("short bitmap in column \"active\"", shorter(flags, 0), rows = 9)
        assertRefused("does not match the schema", counts.with(buffers = counts.buffers + ByteArray(8)))
    }
}
