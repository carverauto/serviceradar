package com.serviceradar.mobile.core

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * A part of a file, little endian.
 *
 * Positions and lengths come from the file, so every read checks them. They are 64-bit, and
 * the checks compare without adding, so that no value can overflow.
 */
internal class ByteRange private constructor(private val file: ByteBuffer, private val start: Int, val size: Int) {
    constructor(file: ByteArray) : this(ByteBuffer.wrap(file).order(ByteOrder.LITTLE_ENDIAN), 0, file.size)

    fun part(offset: Long, length: Long): ByteRange = ByteRange(file, indexOf(offset, length), length.toInt())

    fun byte(offset: Long): Byte = file.get(indexOf(offset, 1))

    fun short(offset: Long): Short = file.getShort(indexOf(offset, 2))

    fun int(offset: Long): Int = file.getInt(indexOf(offset, 4))

    fun long(offset: Long): Long = file.getLong(indexOf(offset, 8))

    /** Bits are numbered from the lowest bit of each byte. */
    fun bit(index: Int): Boolean = byte(index / 8L).toInt() shr (index % 8) and 1 == 1

    fun text(offset: Long, length: Long): String =
        String(file.array(), indexOf(offset, length), length.toInt(), Charsets.UTF_8)

    /** The index in the file of [length] bytes at [offset]. */
    private fun indexOf(offset: Long, length: Long): Int {
        if (length < 0 || length > size || offset < 0 || offset > size - length) {
            throw ArrowException("damaged Arrow file: $length bytes at $offset are outside a part of $size bytes")
        }
        return start + offset.toInt()
    }
}
