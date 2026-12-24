package com.serviceradar.mobile.core

import java.nio.ByteBuffer
import java.nio.ByteOrder

/** A part of a FlatBuffers message to write. */
sealed interface FlatPart {
    /** Fields by slot. A value is a Byte, Short, Int, Long or [FlatPart]. */
    class Table(vararg val fields: Pair<Int, Any>) : FlatPart

    class Text(val value: String) : FlatPart

    class Tables(val items: List<Table>) : FlatPart

    /** A vector of [count] structs made only of 64-bit numbers. */
    class Structs(val count: Int, val numbers: List<Long>) : FlatPart
}

/** Writes parents before children, because references point forwards. Every field takes 8 bytes. */
class FlatBufferWriter private constructor() {
    private val out = ByteBuffer.allocate(256 * 1024).order(ByteOrder.LITTLE_ENDIAN)

    private fun write(part: FlatPart): Int = when (part) {
        is FlatPart.Table -> writeTable(part)

        is FlatPart.Text -> writeText(part.value)

        is FlatPart.Tables -> {
            val start = out.position()
            out.putInt(part.items.size)
            skip(part.items.size * 4)
            part.items.forEachIndexed { index, item -> refer(start + 4 + index * 4, item) }
            start
        }

        is FlatPart.Structs -> {
            skip(4)
            val start = out.position()
            out.putInt(part.count)
            part.numbers.forEach(out::putLong)
            start
        }
    }.also { skip(-out.position() and 7) }

    private fun writeTable(table: FlatPart.Table): Int {
        val slots = (table.fields.maxOfOrNull { it.first } ?: -1) + 1
        val vtable = out.position()
        out.putShort((4 + slots * 2).toShort())
        out.putShort((8 + table.fields.size * 8).toShort())
        table.fields.forEachIndexed { index, (slot, _) ->
            out.putShort(vtable + 4 + slot * 2, (8 + index * 8).toShort())
        }
        skip(slots * 2)
        skip(-out.position() and 7)

        val start = out.position()
        out.putInt(start - vtable)
        skip(4 + table.fields.size * 8)
        table.fields.forEachIndexed { index, (_, value) ->
            val field = start + 8 + index * 8
            when (value) {
                is Byte -> out.put(field, value)
                is Short -> out.putShort(field, value)
                is Int -> out.putInt(field, value)
                is Long -> out.putLong(field, value)
                is FlatPart -> refer(field, value)
                else -> error("cannot write $value")
            }
        }
        return start
    }

    private fun writeText(text: String): Int {
        val start = out.position()
        val bytes = text.toByteArray()
        out.putInt(bytes.size).put(bytes).put(0)
        return start
    }

    private fun refer(field: Int, part: FlatPart) {
        out.putInt(field, write(part) - field)
    }

    private fun skip(bytes: Int) {
        out.position(out.position() + bytes)
    }

    companion object {
        fun write(root: FlatPart.Table): ByteArray = FlatBufferWriter().run {
            skip(8)
            refer(0, root)
            out.array().copyOf(out.position())
        }
    }
}
