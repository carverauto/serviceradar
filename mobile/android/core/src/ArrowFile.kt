package com.serviceradar.mobile.core

// The part of the Arrow file format that ServiceRadar sends for a map layer: one record batch,
// uncompressed, with Boolean, Int64, Float64 and UTF-8 columns. The slots and numbers below are
// from File.fbs, Message.fbs and Schema.fbs of https://github.com/apache/arrow/tree/main/format.

private const val MAX_COLUMNS = 64
private const val MAX_ROWS = 20_000

/** Names may overlap in the file, so without a limit a small file could fill the memory. */
private const val MAX_NAME_BYTES = 1024

private const val MAGIC = "ARROW1"

/** The magic with its padding, the length of the footer and the magic again. */
private const val MIN_FILE_BYTES = 8 + 4 + 6
private const val METADATA_V5 = 4
private const val RECORD_BATCH = 3
private const val BLOCK_BYTES = 24
private const val NODE_BYTES = 16
private const val BUFFER_BYTES = 16

private enum class ColumnType { Bool, Int64, Float64, Utf8 }

/** The names of the union Type, by number. */
private val TYPES =
    listOf(
        "none", "Null", "Int", "FloatingPoint", "Binary", "Utf8", "Bool", "Decimal", "Date", "Time", "Timestamp",
        "Interval", "List", "Struct", "Union", "FixedSizeBinary", "FixedSizeList", "Map", "Duration", "LargeBinary",
        "LargeUtf8", "LargeList", "RunEndEncoded", "BinaryView", "Utf8View", "ListView", "LargeListView",
    )

internal fun decodeArrowFile(bytes: ByteArray): ArrowTable {
    if (bytes.size > ArrowTable.MAX_BYTES) unsupported("${bytes.size} bytes, the limit is ${ArrowTable.MAX_BYTES}")
    val file = ByteRange(bytes)
    val end = file.size - MAGIC.length.toLong()
    if (file.size < MIN_FILE_BYTES || file.text(0, 6) != MAGIC ||
        file.text(end, 6) != MAGIC
    ) {
        throw ArrowException("not an Arrow file")
    }

    // magic, padding, messages, footer, length of the footer, magic
    val footerLength = file.int(end - 4).toLong()
    val footer = FlatTable.root(file.part(end - 4 - footerLength, footerLength))
    val version = footer.short(0).toInt()
    if (version != METADATA_V5) unsupported("metadata version V${version + 1} instead of V5")
    val columns = columnTypes(footer.table(1) ?: damaged("no schema"))
    val blocks = footer.structs(3, BLOCK_BYTES)
    if (blocks.size != BLOCK_BYTES) unsupported("${blocks.size / BLOCK_BYTES} record batches instead of one")
    return RecordBatch(file, blocks).table(columns)
}

private fun columnTypes(schema: FlatTable): Map<String, ColumnType> {
    if (schema.short(0).toInt() != 0) unsupported("big endian values")
    val count = schema.length(1)
    if (count > MAX_COLUMNS) unsupported("$count columns, the limit is $MAX_COLUMNS")
    val types = LinkedHashMap<String, ColumnType>()
    for (index in 0 until count.toInt()) {
        val field = schema.tableIn(1, index) ?: damaged("no column $index")
        if (field.length(0) > MAX_NAME_BYTES) unsupported("a column name of ${field.length(0)} bytes")
        val name = field.text(0)
        if (field.has(4)) unsupported("column \"$name\" uses a dictionary")
        val typeName = typeName(field)
        val type =
            ColumnType.entries.find { it.name == typeName } ?: unsupported("column \"$name\" has the type $typeName")
        if (types.put(name, type) != null) unsupported("two columns are named \"$name\"")
    }
    return types
}

private fun typeName(field: FlatTable): String {
    val number = field.byte(2).toUByte().toInt()
    val type = field.table(3) ?: damaged("a column without a type")
    return when (val name = TYPES.getOrNull(number) ?: "type $number") {
        "Int" -> (if (type.byte(1) == 0.toByte()) "UInt" else "Int") + type.int(0)
        "FloatingPoint" -> listOf("Float16", "Float32", "Float64").getOrNull(type.short(0).toInt()) ?: name
        else -> name
    }
}

/** The record batch at the only entry of [blocks]: a message, then a body with the buffers of all columns. */
private class RecordBatch(file: ByteRange, blocks: ByteRange) {
    private val body: ByteRange
    private val rowCount: Int
    private val nodes: ByteRange
    private val buffers: ByteRange
    private var buffersRead = 0

    init {
        val offset = blocks.long(0)
        val metadataLength = blocks.int(8).toLong()
        val metadata = file.part(offset, metadataLength)
        body = file.part(offset + metadataLength, blocks.long(16))

        if (metadata.int(0) != -1) unsupported("a message in the format before Arrow 0.15")
        val message = FlatTable.root(metadata.part(8, metadata.int(4).toLong()))
        val kind = message.byte(1).toInt()
        val batch = message.table(2)
        if (kind != RECORD_BATCH || batch == null) damaged("message type $kind instead of a record batch")
        if (batch.has(3)) unsupported("compression")

        val rows = batch.long(0)
        if (rows > MAX_ROWS) unsupported("$rows rows, the limit is $MAX_ROWS")
        if (rows < 0) damaged("$rows rows")
        rowCount = rows.toInt()
        nodes = batch.structs(1, NODE_BYTES)
        buffers = batch.structs(2, BUFFER_BYTES)
    }

    fun table(types: Map<String, ColumnType>): ArrowTable {
        if (nodes.size != types.size * NODE_BYTES) damaged("the batch does not match the schema")
        val columns = LinkedHashMap<String, ArrowColumn>()
        types.entries.forEachIndexed { index, (name, type) -> columns[name] = column(index, name, type) }
        if (buffers.size != buffersRead * BUFFER_BYTES) damaged("the batch does not match the schema")
        return ArrowTable(rowCount, columns)
    }

    private fun column(index: Int, name: String, type: ColumnType): ArrowColumn {
        if (nodes.long(index * 16L) != rowCount.toLong()) damaged("column \"$name\" has another number of rows")
        return when (type) {
            ColumnType.Bool -> ArrowColumn.Bool(rowCount, validity(index, name), buffer((rowCount + 7) / 8))
            ColumnType.Int64 -> ArrowColumn.Int64(rowCount, validity(index, name), buffer(rowCount * 8))
            ColumnType.Float64 -> ArrowColumn.Float64(rowCount, validity(index, name), buffer(rowCount * 8))
            ColumnType.Utf8 -> utf8(index, name)
        }
    }

    private fun utf8(index: Int, name: String): ArrowColumn {
        val validity = validity(index, name)
        // One offset more than rows, but a column without rows may have none.
        val count = if (rowCount == 0) 0 else rowCount + 1
        val offsets = buffer(count * 4)
        val text = buffer(0)
        var start = 0
        for (entry in 0 until count) {
            val next = offsets.int(entry * 4L)
            if (next < start || next > text.size) damaged("a text offset of column \"$name\"")
            start = next
        }
        return ArrowColumn.Utf8(rowCount, validity, offsets, text)
    }

    /** Returns null when no value is null: writers may then leave the bitmap out. */
    private fun validity(index: Int, name: String): ByteRange? {
        val nullCount = nodes.long(index * 16L + 8)
        val bitmap = buffer(0)
        if (bitmap.size == 0) {
            if (nullCount != 0L) damaged("column \"$name\" does not say which values are null")
            return null
        }
        if (bitmap.size < (rowCount + 7) / 8) damaged("a short bitmap in column \"$name\"")
        return bitmap
    }

    /** The next buffer of the batch. Buffers may be longer than needed. */
    private fun buffer(neededBytes: Int): ByteRange {
        val entry = buffers.part(buffersRead++ * 16L, BUFFER_BYTES.toLong())
        val buffer = body.part(entry.long(0), entry.long(8))
        if (buffer.size < neededBytes) damaged("a buffer of ${buffer.size} bytes instead of $neededBytes")
        return buffer
    }
}

private fun unsupported(what: String): Nothing = throw ArrowException("unsupported Arrow file: $what")

private fun damaged(what: String): Nothing = throw ArrowException("damaged Arrow file: $what")
