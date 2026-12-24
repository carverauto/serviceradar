package com.serviceradar.mobile.explore.device

/** A name in the order in which a person counts: "Gi1/0/2" stands before "Gi1/0/10". */
class NaturalName(name: String) : Comparable<NaturalName> {
    /** Digits without the zeros at their front, or what stands between them. */
    private class Piece(val isNumber: Boolean, val bytes: ByteArray) : Comparable<Piece> {
        override fun compareTo(other: Piece): Int = when {
            isNumber != other.isNumber -> if (isNumber) -1 else 1
            isNumber && bytes.size != other.bytes.size -> bytes.size.compareTo(other.bytes.size)
            else -> compareEach(bytes.map { it.toUByte() }, other.bytes.map { it.toUByte() })
        }
    }

    private val pieces = PIECE.findAll(name.lowercase()).map { match ->
        val isNumber = match.value.first() in '0'..'9'
        Piece(isNumber, (if (isNumber) match.value.trimStart('0') else match.value).toByteArray())
    }.toList()

    override fun compareTo(other: NaturalName): Int = compareEach(pieces, other.pieces)

    private companion object {
        val PIECE = Regex("[0-9]+|[^0-9]+")

        /** The first difference counts, and otherwise the shorter one stands first. */
        fun <T : Comparable<T>> compareEach(left: List<T>, right: List<T>): Int =
            left.zip(right) { first, second -> first.compareTo(second) }.firstOrNull { it != 0 }
                ?: left.size.compareTo(right.size)
    }
}
