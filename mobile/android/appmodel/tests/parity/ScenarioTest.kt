package com.serviceradar.mobile.appmodel.parity

import java.time.Instant
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.Parameterized

/** Plays the scenarios both apps share. The iOS app plays the same files. */
@RunWith(Parameterized::class)
class ScenarioTest(private val name: String) {
    @Test
    fun appAnswersAsTheScenarioSays() = runTest {
        val phone = ScenarioPhone(this, start())
        Scenario.read(name).steps.forEachIndexed { number, step ->
            when (step) {
                is Scenario.Step.Answers -> phone.server.change(step.byRequest)

                is Scenario.Step.Action -> phone.perform(step.name, step.parameters)

                is Scenario.Step.Expect -> {
                    // Read also when it is not expected, so that the next step starts from here.
                    val sent = phone.value("sent")
                    for ((key, expected) in step.values) {
                        val at = "$name, step $number: $key"
                        when (key) {
                            "sent" -> assertEquals(at, inAnyOrder(expected), inAnyOrder(sent))
                            "stills" -> assertEquals(at, expected, asked(phone.value(key), expected))
                            else -> assertEquals(at, expected, phone.value(key))
                        }
                    }
                }
            }
            assertEquals("$name, step $number", emptyList<String>(), phone.server.problems)
        }
    }

    /** The older scenarios say nothing about the age of a still. */
    private fun asked(stills: JsonElement, expected: JsonElement) = JsonObject(
        stills.jsonObject.mapValues { (title, still) ->
            val names = expected.jsonObject[title]?.jsonObject?.keys.orEmpty()
            JsonObject(still.jsonObject.filterKeys { it != "age" || it in names })
        },
    )

    private fun start(): Instant = if (name.matches(TIMELESS)) Instant.EPOCH else NOON

    private fun inAnyOrder(items: JsonElement) = items.jsonArray.groupingBy { it }.eachCount()

    companion object {
        private val NOON: Instant = Instant.parse("2026-06-12T12:00:00Z")

        /** What a camera does is told without the time of the day, on which it would load the list of today again. */
        private val TIMELESS = Regex("camera_(live|thumbnail|ticket|recordings(?!_lengths|_edges)).*")

        @JvmStatic
        @Parameterized.Parameters(name = "{0}")
        fun names(): List<String> = Scenario.listed()
    }
}
