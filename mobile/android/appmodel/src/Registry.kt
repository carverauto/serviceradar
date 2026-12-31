package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.InstallationAddress
import java.time.Instant
import java.util.UUID
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray

/** The provisional [id] identifies this phone to the server and stays the same after saving. */
data class Installation(val id: UUID, val address: InstallationAddress, val lastUsed: Instant) {
    val displayName: String
        get() = address.displayName
}

/** The host, with the port when it is not the usual one. */
val InstallationAddress.displayName: String
    get() = origin.removePrefix("https://")

/** The list of saved installations exists but cannot be understood. It is left as it is. */
class UnreadableRegistryException(cause: Exception) : Exception("unreadable list of installations", cause)

/** The saved installations. One of them is active, unless there are none. */
data class Registry(val installations: List<Installation> = emptyList(), val activeId: UUID? = null) {
    init {
        require(installations.distinctBy { it.id }.size == installations.size) { "the same id twice" }
        require(installations.distinctBy { it.address }.size == installations.size) { "the same address twice" }
        require((activeId == null) == installations.isEmpty()) { "no active installation" }
        require(activeId == null || installations.any { it.id == activeId }) { "unknown active installation" }
    }

    val active: Installation?
        get() = find(activeId)

    fun find(id: UUID?): Installation? = installations.find { it.id == id }

    fun find(address: InstallationAddress): Installation? = installations.find { it.address == address }

    /** Makes [address] the active installation. [newId] is used when it was not saved before. */
    fun add(address: InstallationAddress, newId: UUID, now: Instant): Registry {
        find(address)?.let { return select(it.id, now) }
        return Registry(installations + Installation(newId, address, now), newId).used(activeId, now)
    }

    /** The installation that is left was also in use until now. */
    fun select(id: UUID, now: Instant): Registry = copy(activeId = id).used(id, now).used(activeId, now)

    /** The installation used last takes the place of a removed active one. */
    fun remove(id: UUID): Registry {
        val left = installations.filterNot { it.id == id }
        return Registry(left, if (id == activeId) left.maxByOrNull { it.lastUsed }?.id else activeId)
    }

    private fun used(id: UUID?, now: Instant): Registry =
        copy(installations = installations.map { if (it.id == id) it.copy(lastUsed = now) else it })

    fun encode(): ByteArray = buildJsonObject {
        put("version", VERSION)
        put("active", activeId?.toString())
        putJsonArray("installations") {
            for (installation in installations) {
                addJsonObject {
                    put("id", installation.id.toString())
                    put("address", installation.address.origin)
                    put("last_used", installation.lastUsed.toString())
                }
            }
        }
    }.toString().toByteArray()

    companion object {
        private const val VERSION = 1

        /** @throws UnreadableRegistryException also when only one entry is damaged. */
        fun decode(bytes: ByteArray): Registry = try {
            val document = Json.parseToJsonElement(bytes.decodeToString()).jsonObject
            val version = document.getValue("version").jsonPrimitive.int
            require(version == VERSION) { "version $version" }
            Registry(
                document.getValue("installations").jsonArray.map { installation(it.jsonObject) },
                document.getValue("active").jsonPrimitive.contentOrNull?.let(UUID::fromString),
            )
        } catch (e: RuntimeException) {
            throw UnreadableRegistryException(e)
        }

        private fun installation(entry: JsonObject) = Installation(
            UUID.fromString(entry.text("id")),
            InstallationAddress.parse(entry.text("address")),
            Instant.parse(entry.text("last_used")),
        )

        private fun JsonObject.text(name: String): String = getValue(name).jsonPrimitive.content
    }
}
