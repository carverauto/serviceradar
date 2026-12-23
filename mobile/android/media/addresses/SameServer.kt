package com.serviceradar.mobile.media

import java.net.URI
import java.net.URISyntaxException

/** Whether [address], which stood in the playlist at [playlist] or came from it, is on the same server. */
fun isSameServer(playlist: String, address: String): Boolean = try {
    val expected = URI(playlist)
    val actual = URI(address)
    expected.host != null && server(expected) == server(actual)
} catch (_: URISyntaxException) {
    false
}

private fun server(address: URI) = listOf(address.scheme?.lowercase(), address.host?.lowercase(), port(address))

private fun port(address: URI) = if (address.port == -1 && address.scheme.equals("https", true)) HTTPS else address.port

private const val HTTPS = 443
