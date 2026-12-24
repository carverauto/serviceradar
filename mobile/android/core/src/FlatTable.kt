package com.serviceradar.mobile.core

/**
 * A FlatBuffers table, the encoding of Arrow's metadata.
 *
 * [position] is relative to [buffer]. The table starts with the distance back to its vtable, which
 * lists for each field, or slot, where it is in the table. A field that is not listed has its default.
 */
internal class FlatTable private constructor(private val buffer: ByteRange, private val position: Long) {
    private val vtable = (position - buffer.int(position)).let { buffer.part(it, unsigned(buffer.short(it)).toLong()) }

    fun has(slot: Int): Boolean = fieldAt(slot) != null

    fun byte(slot: Int): Byte = fieldAt(slot)?.let(buffer::byte) ?: 0

    fun short(slot: Int): Short = fieldAt(slot)?.let(buffer::short) ?: 0

    fun int(slot: Int): Int = fieldAt(slot)?.let(buffer::int) ?: 0

    fun long(slot: Int): Long = fieldAt(slot)?.let(buffer::long) ?: 0

    fun table(slot: Int): FlatTable? = fieldAt(slot)?.let { FlatTable(buffer, target(it)) }

    /** The number of elements of a vector, or of bytes of a string. */
    fun length(slot: Int): Long = fieldAt(slot)?.let { unsignedInt(target(it)) } ?: 0

    fun text(slot: Int): String = fieldAt(slot)?.let { buffer.text(target(it) + 4, length(slot)) }.orEmpty()

    /** The elements of a vector whose elements are structs of [size] bytes. */
    fun structs(slot: Int, size: Int): ByteRange {
        val field = fieldAt(slot) ?: return buffer.part(0, 0)
        return buffer.part(target(field) + 4, length(slot) * size)
    }

    fun tableIn(slot: Int, index: Int): FlatTable? =
        fieldAt(slot)?.let { FlatTable(buffer, target(target(it) + 4 + index * 4L)) }

    private fun fieldAt(slot: Int): Long? {
        val entry = 4L + slot * 2
        if (entry + 2 > vtable.size) return null
        val offset = unsigned(vtable.short(entry))
        return if (offset == 0) null else position + offset
    }

    private fun target(reference: Long): Long = reference + unsignedInt(reference)

    private fun unsigned(value: Short): Int = value.toInt() and 0xFFFF

    private fun unsignedInt(offset: Long): Long = buffer.int(offset).toLong() and 0xFFFFFFFF

    companion object {
        fun root(buffer: ByteRange): FlatTable = FlatTable(buffer, buffer.int(0).toLong() and 0xFFFFFFFF)
    }
}
