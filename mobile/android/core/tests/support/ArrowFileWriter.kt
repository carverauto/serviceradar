package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.FlatPart.Structs
import com.serviceradar.mobile.core.FlatPart.Table
import com.serviceradar.mobile.core.FlatPart.Tables
import com.serviceradar.mobile.core.FlatPart.Text
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** A column to write. [typeNumber] and [type] are the union Type of Arrow's Schema.fbs. */
class ArrowTestColumn(
    val name: String,
    val typeNumber: Int,
    val type: Table,
    val nullCount: Int,
    val buffers: List<ByteArray>,
    val dictionary: Table? = null,
) {
    fun with(nullCount: Int = this.nullCount, buffers: List<ByteArray> = this.buffers, dictionary: Table? = null) =
        ArrowTestColumn(name, typeNumber, type, nullCount, buffers, dictionary)

    companion object {
        fun booleans(name: String, values: List<Boolean?>) =
            of(name, 6, Table(), values, bitmap(values.map { it == true }))

        fun longs(name: String, values: List<Long?>) =
            of(name, 2, Table(0 to 64, 1 to 1.toByte()), values, numbers(values.map { it ?: 0 }))

        fun doubles(name: String, values: List<Double?>) =
            of(name, 3, Table(0 to 2.toShort()), values, numbers(values.map { (it ?: 0.0).toRawBits() }))

        fun texts(name: String, values: List<String?>): ArrowTestColumn {
            val bytes = values.map { it.orEmpty().toByteArray() }
            val offsets = bytes.runningFold(0) { end, text -> end + text.size }
            return of(name, 5, Table(), values, offsets(offsets), bytes.fold(ByteArray(0), ByteArray::plus))
        }

        fun offsets(values: List<Int>): ByteArray =
            littleEndian(values.size * 4).also { values.forEach(it::putInt) }.array()

        private fun numbers(values: List<Long>): ByteArray =
            littleEndian(values.size * 8).also { values.forEach(it::putLong) }.array()

        private fun of(name: String, typeNumber: Int, type: Table, values: List<Any?>, vararg buffers: ByteArray) =
            ArrowTestColumn(
                name,
                typeNumber,
                type,
                values.count { it == null },
                listOf(bitmap(values.map { it != null })) + buffers,
            )

        private fun bitmap(bits: List<Boolean>): ByteArray {
            val bytes = ByteArray((bits.size + 7) / 8)
            bits.forEachIndexed { i, bit -> if (bit) bytes[i / 8] = (bytes[i / 8].toInt() or (1 shl i % 8)).toByte() }
            return bytes
        }
    }
}

/** An Arrow file to write, also one that the server never sends. */
class ArrowTestFile(
    private val rowCount: Int,
    private val columns: List<ArrowTestColumn>,
    private val metadataVersion: Int = 4,
    private val endianness: Int = 0,
    private val batches: Int = 1,
    private val compression: Table? = null,
) {
    fun write(): ByteArray {
        val file = ByteArrayOutputStream()
        file.write("ARROW1\u0000\u0000".toByteArray())
        val blocks = mutableListOf<Long>()
        repeat(batches) {
            val body = body()
            val message = message(body.size)
            blocks += listOf(file.size().toLong(), message.size.toLong(), body.size.toLong())
            file.write(message)
            file.write(body)
        }
        val schema = Table(0 to endianness.toShort(), 1 to Tables(columns.map(::field)))
        val footer =
            FlatBufferWriter.write(Table(0 to metadataVersion.toShort(), 1 to schema, 3 to Structs(batches, blocks)))
        file.write(footer)
        file.write(littleEndian(4).putInt(footer.size).array())
        file.write("ARROW1".toByteArray())
        return file.toByteArray()
    }

    private fun field(column: ArrowTestColumn): Table {
        val fields =
            listOf(0 to Text(column.name), 1 to 1.toByte(), 2 to column.typeNumber.toByte(), 3 to column.type)
        return Table(*(fields + listOfNotNull(column.dictionary?.let { 4 to it })).toTypedArray())
    }

    private fun message(bodyLength: Int): ByteArray {
        val nodes = columns.flatMap { listOf(rowCount.toLong(), it.nullCount.toLong()) }
        val buffers = mutableListOf<Long>()
        var offset = 0L
        for (buffer in columns.flatMap { it.buffers }) {
            buffers += listOf(offset, buffer.size.toLong())
            offset += padded(buffer.size)
        }
        val batch =
            listOf(
                0 to rowCount.toLong(),
                1 to Structs(columns.size, nodes),
                2 to Structs(buffers.size / 2, buffers),
            ) + listOfNotNull(compression?.let { 3 to it })
        val metadata =
            FlatBufferWriter.write(
                Table(
                    0 to metadataVersion.toShort(),
                    1 to 3.toByte(),
                    2 to Table(*batch.toTypedArray()),
                    3 to bodyLength.toLong(),
                ),
            )
        return littleEndian(8 + metadata.size).putInt(-1).putInt(metadata.size).put(metadata).array()
    }

    private fun body(): ByteArray {
        val body = ByteArrayOutputStream()
        columns.flatMap { it.buffers }.forEach { body.write(it.copyOf(padded(it.size))) }
        return body.toByteArray()
    }

    private fun padded(size: Int): Int = (size + 7) / 8 * 8
}

private fun littleEndian(size: Int): ByteBuffer = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
