package com.serviceradar.mobile.core

import io.kotest.property.Arb
import io.kotest.property.arbitrary.Codepoint
import io.kotest.property.arbitrary.bind
import io.kotest.property.arbitrary.boolean
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.double
import io.kotest.property.arbitrary.flatMap
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.long
import io.kotest.property.arbitrary.map
import io.kotest.property.arbitrary.of
import io.kotest.property.arbitrary.orNull
import io.kotest.property.arbitrary.printableAscii
import io.kotest.property.arbitrary.string
import io.kotest.property.checkAll
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class ArrowPropertyTest {
    /** A column to write under a given name, and its values. */
    private class Sample(val values: List<Any?>, val named: (String) -> ArrowTestColumn)

    private fun <T : Any> samples(rows: Int, values: Arb<T>, write: (String, List<T?>) -> ArrowTestColumn) =
        Arb.list(values.orNull(0.2), rows..rows).map { cells -> Sample(cells) { name -> write(name, cells) } }

    private val texts =
        Arb.bind(
            Arb.string(0..12, Codepoint.printableAscii()),
            Arb.of("", "\u00fc", "\u6771\u4eac", "\ud834\udd1e"),
        ) { ascii, other -> ascii + other }

    private val tables =
        Arb.int(0..40).flatMap { rows ->
            val column =
                Arb.choice(
                    samples(rows, Arb.boolean(), ArrowTestColumn::booleans),
                    samples(rows, Arb.long(), ArrowTestColumn::longs),
                    samples(rows, Arb.double(), ArrowTestColumn::doubles),
                    samples(rows, texts, ArrowTestColumn::texts),
                )
            Arb.list(column, 0..6).map { columns -> rows to columns }
        }

    @Test
    fun readsEveryTableAsWritten() {
        runBlocking {
            checkAll(1_000, tables) { (rows, columns) ->
                val written = columns.mapIndexed { index, column -> column.named("column $index") }
                val table = ArrowTable.decode(ArrowTestFile(rows, written).write())
                assertEquals(rows, table.rowCount)
                assertEquals(written.map { it.name }, table.columns.keys.toList())
                assertEquals(columns.map { it.values }, table.cells().values.toList())
            }
        }
    }

    private val file =
        ArrowTestFile(
            3,
            listOf(
                ArrowTestColumn.booleans("active", listOf(true, null, false)),
                ArrowTestColumn.longs("count", listOf(1, null, 3)),
                ArrowTestColumn.doubles("ratio", listOf(null, 0.5, 1.5)),
                ArrowTestColumn.texts("name", listOf("SITE01", null, "SITE03")),
            ),
        ).write()

    @Test
    fun refusesAFileThatWasCutOff() {
        for (length in file.indices) {
            assertThrows("$length bytes", ArrowException::class.java) { ArrowTable.decode(file.copyOf(length)) }
        }
    }

    /** Puts extreme numbers in every place of the file, so in every offset, length and count. */
    @Test
    fun noNumberInTheFileCanMakeTheReaderFail() {
        val extremes =
            listOf(0, 1, -1, file.size.toLong(), Int.MAX_VALUE.toLong(), Int.MIN_VALUE.toLong(), 0xFFFFFFFF) +
                listOf(Long.MAX_VALUE, Long.MIN_VALUE, Long.MAX_VALUE - 7, 1L shl 32)
        for (offset in 0..file.size - 8) {
            for (number in extremes) {
                for (bytes in listOf(2, 4, 8)) {
                    val damaged = file.copyOf()
                    val value = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(number).array()
                    value.copyInto(damaged, offset, 0, bytes)
                    try {
                        ArrowTable.decode(damaged).cells()
                    } catch (_: ArrowException) {
                        // Refused.
                    } catch (e: Exception) {
                        throw AssertionError("$bytes bytes of $number at $offset", e)
                    }
                }
            }
        }
    }
}
