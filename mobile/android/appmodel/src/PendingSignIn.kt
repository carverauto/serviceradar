package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.SignInAttempt
import java.util.UUID
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/** A sign-in that waits for the browser. Android may stop the app meanwhile, so it is stored. */
class PendingSignIn(
    val installationId: UUID,
    val attempt: SignInAttempt,
    // An unconfirmed address is kept with its own pending PKCE attempt only.
    val newAddress: InstallationAddress? = null,
) {
    fun encode(): ByteArray = buildJsonObject {
        put("installation_id", installationId.toString())
        newAddress?.let { put("new_address", it.origin) }
        put("state", attempt.state)
        put("code_verifier", attempt.codeVerifier)
    }.toString().toByteArray()

    companion object {
        /** Returns null when [bytes] hold no sign-in. The user can start another one. */
        fun decode(bytes: ByteArray): PendingSignIn? = readOrNull(bytes) { fields ->
            PendingSignIn(
                UUID.fromString(fields.getValue("installation_id").jsonPrimitive.content),
                SignInAttempt(
                    state = fields.getValue("state").jsonPrimitive.content,
                    codeVerifier = fields.getValue("code_verifier").jsonPrimitive.content,
                ),
                fields["new_address"]?.let { InstallationAddress.parse(it.jsonPrimitive.content) },
            )
        }
    }
}

/** Returns null when [bytes] are not a JSON object that [read] accepts. */
internal fun <T : Any> readOrNull(bytes: ByteArray, read: (JsonObject) -> T): T? = try {
    read(Json.parseToJsonElement(bytes.decodeToString()).jsonObject)
} catch (_: RuntimeException) {
    null
}
