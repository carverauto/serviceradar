package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.Feature
import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** A file of `contracts/mobile/scenarios`. The README there describes the format. */
class Scenario(val steps: List<Step>) {
    sealed interface Step {
        class Answers(val byRequest: JsonObject) : Step

        class Action(val name: String, val parameters: JsonObject) : Step

        class Expect(val values: JsonObject) : Step
    }

    companion object {
        /** The scenarios of every feature this app has, also of the unreleased ones. */
        fun listed(): List<String> {
            val list = Json.parseToJsonElement(File(variable("FEATURES")).readText())
            val ids = Feature.entries.map { it.id }
            val names =
                list.jsonObject.getValue("features").jsonArray
                    .map { it.jsonObject }
                    .filter { it.getValue("id").text in ids }
                    .flatMap { feature -> feature.getValue("scenarios").jsonArray.map { it.text } }
            check(names.isNotEmpty()) { "the features of this app name no scenario" }
            return names.distinct().sorted()
        }

        fun read(name: String): Scenario {
            val file = Json.parseToJsonElement(contract("scenarios/$name").readText()).jsonObject
            val before = file["after"]?.let { read(it.text).steps }.orEmpty()
            return Scenario(before + file.getValue("steps").jsonArray.map { step(it.jsonObject) })
        }

        private fun step(fields: JsonObject): Step {
            val answers = fields["answers"]
            val expected = fields["expect"]
            val action = fields["do"]
            return when {
                answers != null && fields.size == 1 -> Step.Answers(answers.jsonObject)
                expected != null && fields.size == 1 -> Step.Expect(expected.jsonObject)
                action != null -> Step.Action(action.text, JsonObject(fields - "do"))
                else -> error("unknown step ${fields.keys}")
            }
        }
    }
}

/** A file of `contracts/mobile`. */
fun contract(path: String): File = File(variable("CONTRACTS_BUILD_FILE")).resolveSibling(path)

val JsonElement.text: String
    get() = jsonPrimitive.also { check(it.isString) { "not a text: $it" } }.content

private fun variable(name: String): String = checkNotNull(System.getenv(name)) { "$name is not set" }
