package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class SrqlCatalogTest {
    private val catalog = SrqlCatalog.decode(
        """{"entities":{
              "logs":{"fields":{"filter":["severity","service_name","body"]},"enums":{"severity":["error","warn"]}},
              "locations":{},
              "devices":{"fields":{"filter":[${List(12) {
            "\"field_%02d\"".format(it)
        }.joinToString()}]},"enums":null}},
            "control_tokens":["sort:","time:"]}""".toByteArray(),
    )

    private fun words(text: String, cursor: Int = text.length) = catalog.suggestions(text, cursor).map { it.word }

    @Test
    fun offersWhatFitsTheWordAtTheCursor() {
        assertEquals(listOf("in:locations", "in:logs"), words("in:lo"))
        assertEquals(listOf("service_name:", "severity:", "sort:"), words("in:logs S"))
        assertEquals(listOf("severity:error", "severity:warn"), words("in:logs severity:"))
        assertEquals("a word that is complete", emptyList<String>(), words("in:logs severity:warn"))
        assertEquals("nothing is typed yet", emptyList<String>(), words("in:logs "))
        assertEquals("at most eight", 8, words("in:devices f").size)
        assertEquals("what comes after the cursor does not count", listOf("in:logs"), words("in:log body", cursor = 6))
    }

    @Test
    fun aWordTakesThePlaceOfItsLettersOnly() {
        val text = "in:logs sev time:last_1h"
        val suggestion = catalog.suggestions(text, cursor = 11).single()
        assertEquals("in:logs severity: time:last_1h", suggestion.appliedTo(text))
        assertEquals("in:logs severity:".length, suggestion.cursorAfter)
    }

    @Test
    fun anAnswerWithoutEntitiesIsNotACatalog() {
        assertThrows(ApiException.Unexpected::class.java) { SrqlCatalog.decode("{}".toByteArray()) }
    }
}
