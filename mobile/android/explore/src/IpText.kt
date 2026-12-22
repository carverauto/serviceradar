package com.serviceradar.mobile.explore

/** Tells an address from other text without asking the network, as the platform's own reader may do. */
internal object IpText {
    private const val V4_BITS = 32
    private const val V6_BITS = 128
    private const val V6_GROUPS = 8
    private val V6_GROUP = Regex("[0-9a-fA-F]{1,4}")
    private val V4_PART = Regex("0|[1-9][0-9]{0,2}")
    private val NETWORK_BITS = Regex("[0-9]{1,3}")
    private val MAC_SEPARATORS = Regex("[:.-]")
    private val MAC = Regex("[0-9a-fA-F]{12}")

    fun isAddress(text: String): Boolean = isV4(text) || isV6(text)

    /** An address with the number of bits that count, such as "192.0.2.0/24". */
    fun isNetwork(text: String): Boolean {
        val address = text.substringBefore('/')
        val bits = text.substringAfter('/', "").takeIf(NETWORK_BITS::matches)?.toInt() ?: return false
        return (isV4(address) && bits <= V4_BITS) || (isV6(address) && bits <= V6_BITS)
    }

    fun isMac(text: String): Boolean = MAC.matches(text.replace(MAC_SEPARATORS, ""))

    private fun isV4(text: String): Boolean =
        text.split('.').let { parts -> parts.size == 4 && parts.all { V4_PART.matches(it) && it.toInt() <= 255 } }

    private fun isV6(text: String): Boolean {
        val halves = text.split("::")
        if (halves.size > 2 || ':' !in text) return false
        val groups = halves.map { half -> if (half.isEmpty()) emptyList() else half.split(':') }
        val last = groups.last().lastOrNull()
        // The last two groups can be written as an IPv4 address.
        val hasV4 = last != null && isV4(last)
        val all = groups.flatten().let { if (hasV4) it.dropLast(1) else it }
        val count = all.size + if (hasV4) 2 else 0
        return all.all(V6_GROUP::matches) && if (halves.size == 2) count < V6_GROUPS else count == V6_GROUPS
    }
}
