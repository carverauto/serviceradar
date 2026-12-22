package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.InstallationAddress
import io.kotest.property.Arb
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.checkAll
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class RegistryTest {
    private fun host(number: Int) = InstallationAddress.parse("host0$number.example.com")

    private fun time(seconds: Int) = Instant.ofEpochSecond(seconds.toLong())

    private fun registryOf(vararg hosts: Int) =
        hosts.fold(Registry()) { registry, number -> registry.add(host(number), UUID.randomUUID(), time(number)) }

    @Test
    fun theSameOriginIsSavedOnce() {
        val both = registryOf(1, 2)
        val again = both.add(
            InstallationAddress.parse("https://HOST01.example.com:443/login"),
            UUID.randomUUID(),
            time(3),
        )
        assertEquals(both.installations.map { it.id }, again.installations.map { it.id })
        assertEquals(both.installations.first().id, again.activeId)
    }

    @Test
    fun theInstallationUsedLastReplacesARemovedActiveOne() {
        val three = registryOf(1, 2, 3)
        val (first, second, third) = three.installations.map { it.id }
        // Leaving the third one also counts as using it.
        val left = three.select(first, time(4)).remove(first)
        assertEquals(third, left.activeId)
        assertEquals(third, left.remove(second).activeId)
        assertNull(left.remove(second).remove(third).active)
    }

    @Test
    fun anyRegistryIsReadAsItWasWritten() = runTest {
        checkAll(200, Arb.list(Arb.int(0..11), 0..12)) { steps ->
            val registry =
                steps.foldIndexed(Registry()) { index, registry, step ->
                    val address = host(step % 4)
                    val saved = registry.find(address)
                    when {
                        step < 8 || saved == null -> registry.add(address, UUID.randomUUID(), time(index))
                        else -> registry.remove(saved.id)
                    }
                }
            assertEquals(registry, Registry.decode(registry.encode()))
        }
    }

    @Test
    fun aDamagedListIsNeverReadAsAShorterOne() {
        val text = registryOf(1, 2).encode().decodeToString()
        val damaged =
            listOf(
                "",
                "[]",
                "{}",
                text.dropLast(1),
                text.replace("\"version\":1", "\"version\":2"),
                text.replace("https://host01", "http://host01"),
                text.replace("host02", "host01"),
                text.replace(Regex("\"active\":\"[^\"]*\""), "\"active\":null"),
                text.replace(Regex("\"active\":\"[^\"]*\""), "\"active\":\"${UUID.randomUUID()}\""),
                text.replaceFirst("last_used", "last_seen"),
            )
        for (document in damaged) {
            assertThrows(document, UnreadableRegistryException::class.java) { Registry.decode(document.toByteArray()) }
        }
    }
}
