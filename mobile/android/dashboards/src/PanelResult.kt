package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import java.time.Instant
import kotlinx.serialization.json.JsonObject

/** Why a panel has no data. [message] is the server's text for the user. */
data class PanelError(val code: Code, val message: String) {
    enum class Code {
        FORBIDDEN,
        STARROCKS_REQUIRED,

        /** Also stands for a code this app does not know. */
        QUERY_FAILED,
    }

    internal companion object {
        fun decode(error: JsonObject) =
            PanelError(enumOrNull(error.text("code")) ?: Code.QUERY_FAILED, error.text("message"))
    }
}

/** The answer for one panel. A failed query has an [error] and is not a failed request. */
data class PanelResult(val panelId: String, val generatedAt: Instant, val data: PanelData?, val error: PanelError?) {
    companion object {
        /** @throws ApiException.Unexpected when [body] is not the answer for a panel. */
        fun decode(body: ByteArray): PanelResult = decodeDocument(body) { document ->
            PanelResult(
                panelId = document.id("panel_id"),
                generatedAt = parseTime(document.text("generated_at")),
                data = document.nestedOrNull("data")?.let(::panelData),
                error = document.nestedOrNull("error")?.let(PanelError::decode),
            )
        }
    }
}
