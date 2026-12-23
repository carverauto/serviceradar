package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.InstallationAddress.Problem
import io.kotest.property.Arb
import io.kotest.property.arbitrary.Codepoint
import io.kotest.property.arbitrary.alphanumeric
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.of
import io.kotest.property.arbitrary.string
import io.kotest.property.checkAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class InstallationAddressTest {
    @Test
    fun reducesToOrigin() {
        mapOf(
            "serviceradar.example.com" to "https://serviceradar.example.com",
            "  ServiceRadar.Example.com \n" to "https://serviceradar.example.com",
            "https://serviceradar.example.com:443/" to "https://serviceradar.example.com",
            "https://serviceradar.example.com/dashboard?tab=1#top" to "https://serviceradar.example.com",
            "https://Bücher.example.com:8443/regal" to "https://xn--bcher-kva.example.com:8443",
            "192.0.2.10:8443" to "https://192.0.2.10:8443",
            "Host_01.example.com:8443/login" to "https://host_01.example.com:8443",
            "https://bü_01.example.com" to "https://xn--b_01-0ra.example.com",
            "https://[2001:db8::1]:8443" to "https://[2001:db8::1]:8443",
        ).forEach { (input, origin) -> assertEquals(origin, InstallationAddress.parse(input).origin) }
    }

    @Test
    fun refuses() {
        mapOf(
            "   " to Problem.EMPTY,
            "http://serviceradar.example.com" to Problem.INSECURE_SCHEME,
            "https://user:secret@serviceradar.example.com" to Problem.EMBEDDED_CREDENTIALS,
            "https://user:secret@bücher.example.com" to Problem.EMBEDDED_CREDENTIALS,
            "https://" to Problem.INVALID,
            // Both would otherwise lead to another host than the one the user sees.
            "straße.example.com" to Problem.INVALID,
            "host01.example.com／.example.net" to Problem.INVALID,
            "serviceradar.example.com:70000" to Problem.INVALID,
        ).forEach { (input, problem) ->
            val refusal =
                assertThrows(input, InstallationAddress.ParseException::class.java) {
                    InstallationAddress.parse(input)
                }
            assertEquals(input, problem, refusal.problem)
        }
    }

    @Test
    fun pastedPagesShareTheHostsOrigin() {
        runBlocking {
            val text = Codepoint.alphanumeric()
            val label = Arb.choice(text, Arb.of(Codepoint('_'.code)))
            checkAll(Arb.string(1..20, label), Arb.int(1..65535), Arb.string(0..20, text)) { label, port, path ->
                val typed = InstallationAddress.parse("$label.example.com:$port")
                val pasted = InstallationAddress.parse("HTTPS://${label.uppercase()}.EXAMPLE.COM:$port/$path")
                assertEquals(typed, pasted)
                assertEquals(typed, InstallationAddress.parse(typed.origin))
            }
        }
    }
}
