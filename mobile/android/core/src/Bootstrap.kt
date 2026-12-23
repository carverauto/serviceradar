package com.serviceradar.mobile.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** A part of the installation. [reason] is a code that says why it is not [available]. */
data class Feature(val id: String, val available: Boolean, val reason: String?)

/**
 * What the signed-in user can do on this installation.
 *
 * Permissions and features this app does not know are kept; screens look up the ones they need.
 */
class Bootstrap private constructor(
    val user: JsonObject,
    val permissions: Set<String>,
    val features: List<Feature>,
    val homeDashboard: JsonObject?,
) {
    companion object {
        val PATH: ServerPath = checkNotNull(ServerPath.parse("/api/mobile/v1/bootstrap"))

        /**
         * @throws ApiException.Unexpected when [body] is not a bootstrap document.
         * @throws IncompatibleInstallationException when the server's API level changed.
         */
        fun decode(body: ByteArray): Bootstrap {
            val document = parseObject(body) ?: refuse()
            ApiLevel.check(document.int("api_level") ?: refuse())
            return Bootstrap(
                user = document["user"] as? JsonObject ?: refuse(),
                permissions = document.array("permissions").mapNotNull(::stringOrNull).toSet(),
                features = document.array("features").mapNotNull { (it as? JsonObject)?.let(::feature) },
                homeDashboard = document["home_dashboard"] as? JsonObject,
            )
        }

        /** Returns null for a malformed entry. The other entries still count. */
        private fun feature(entry: JsonObject): Feature? {
            val id = entry.string("id") ?: return null
            val available = entry.boolean("available") ?: return null
            return Feature(id, available, entry.string("reason"))
        }

        private fun stringOrNull(element: JsonElement): String? =
            (element as? JsonPrimitive)?.takeIf { it.isString }?.content

        private fun JsonObject.array(name: String): JsonArray = this[name] as? JsonArray ?: refuse()

        private fun refuse(): Nothing = throw ApiException.Unexpected(null)
    }
}

suspend fun Session.bootstrap(): Bootstrap = Bootstrap.decode(get(Bootstrap.PATH))
