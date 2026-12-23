package com.serviceradar.mobile.appmodel.parity

import java.time.Instant
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.jsonArray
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
                        if (key == "sent") {
                            assertEquals(at, inAnyOrder(expected), inAnyOrder(sent))
                        } else {
                            assertEquals(at, expected, phone.value(key))
                        }
                    }
                }
            }
            assertEquals("$name, step $number", emptyList<String>(), phone.server.problems)
        }
    }

    /** Only the scenarios of the state of the installation are about the time of day. */
    private fun start(): Instant = if (name.startsWith("home_") ||
        name.startsWith("alert")
    ) {
        Instant.parse("2026-06-12T12:00:00Z")
    } else {
        Instant.EPOCH
    }

    private fun inAnyOrder(items: JsonElement) = items.jsonArray.groupingBy { it }.eachCount()

    companion object {
        @JvmStatic
        @Parameterized.Parameters(name = "{0}")
        fun names(): List<String> = Scenario.listed()
    }
}
