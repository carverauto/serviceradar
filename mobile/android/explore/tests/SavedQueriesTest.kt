package com.serviceradar.mobile.explore

import io.kotest.property.Arb
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.pair
import io.kotest.property.arbitrary.string
import io.kotest.property.checkAll
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class SavedQueriesTest {
    private fun query(name: String, text: String = "in:logs") = SavedQuery(UUID.randomUUID(), name, text, NOW)

    @Test
    fun whatIsStoredIsReadBack() = runBlocking<Unit> {
        checkAll(500, Arb.list(Arb.pair(Arb.string(0..20), Arb.string(0..40)), 0..10), Arb.int(1..3)) { saved, users ->
            val queries = saved.foldIndexed(SavedQueries()) { index, queries, (name, text) ->
                queries.add("user-${index % users}", query(name, text))
            }
            assertEquals(queries, SavedQueries.decode(queries.encode()))
        }
    }

    @Test
    fun aNameStandsForOneQueryOfOneUser() {
        val queries = SavedQueries().add("u-1", query("Errors", "old")).add("u-1", query("Slow"))
            .add("u-1", query("Errors", "new")).add("u-2", query("Errors", "other"))
        assertEquals(listOf("Errors" to "new", "Slow" to "in:logs"), queries.of("u-1").map { it.name to it.text })
        val slow = checkNotNull(queries.named("u-1", "Slow"))
        assertEquals("the name is taken", queries, queries.rename("u-1", slow.id, "Errors"))
        assertEquals(listOf("Errors"), queries.remove("u-1", slow.id).of("u-1").map { it.name })
        assertEquals("other", queries.remove("u-1", slow.id).of("u-2").single().text)
    }

    @Test
    fun aFullListTakesOnlyAReplacement() {
        val full = (1..SavedQueries.MAX_QUERIES).fold(SavedQueries()) { all, number ->
            all.add("u-1", query("$number"))
        }
        assertEquals(full, full.add("u-1", query("one more")))
        assertEquals("changed", full.add("u-1", query("7", "changed")).of("u-1").first().text)
    }

    @Test
    fun namesAreTrimmedAndLimited() {
        assertEquals("Errors", SavedQueries.name("  Errors\n"))
        assertNull(SavedQueries.name("   "))
        assertNull(SavedQueries.name("x".repeat(81)))
        assertEquals(80, SavedQueries.name("x".repeat(80))?.length)
    }

    /** Otherwise the next save would delete what the app cannot read. */
    @Test
    fun aDamagedFileIsNotReadAsEmpty() {
        val whole = SavedQueries().add("u-1", query("Errors")).encode().decodeToString()
        for (text in listOf(
            "",
            "{}",
            whole.dropLast(1),
            whole.replace("\"version\":1", "\"version\":2"),
            whole.replace("\"name\"", "\"title\""),
            """{"version":1,"users":[]}""",
        )) {
            assertThrows(text, UnreadableQueriesException::class.java) { SavedQueries.decode(text.toByteArray()) }
        }
    }
}
