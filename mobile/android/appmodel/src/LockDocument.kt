package com.serviceradar.mobile.appmodel

import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject

/** The setting of the [AppLock] while it is on, as it is stored. */
internal data class LockDocument(val delay: LockDelay, val openUntil: DeviceTime?) {
    fun encode(): ByteArray = buildJsonObject {
        put("delay_seconds", delay.seconds)
        openUntil?.let {
            putJsonObject("open_until") {
                put("boot", it.boot)
                put("millis", it.millis)
            }
        }
    }.toString().toByteArray()

    companion object {
        /** There is a setting, so the lock was on. */
        val UNREADABLE = LockDocument(LockDelay.AT_ONCE, openUntil = null)

        fun decode(bytes: ByteArray): LockDocument = readOrNull(bytes) { fields ->
            val seconds = fields.getValue("delay_seconds").jsonPrimitive.int
            val end =
                fields["open_until"]?.jsonObject?.let {
                    DeviceTime(it.getValue("boot").jsonPrimitive.content, it.getValue("millis").jsonPrimitive.long)
                }
            LockDocument(LockDelay.entries.first { it.seconds == seconds }, end)
        } ?: UNREADABLE
    }
}
