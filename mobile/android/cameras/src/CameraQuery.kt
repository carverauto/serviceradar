package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.explore.AVAILABLE_CAMERA_STATES
import com.serviceradar.mobile.explore.Choice
import com.serviceradar.mobile.explore.Group
import com.serviceradar.mobile.explore.SrqlText

/** What the camera list asks for. [choices] has the title of the choice for each group that has one. */
data class CameraQuery(val choices: Map<String, String> = emptyMap(), val search: String = "") {
    /** What the server gets. */
    val text: String
        get() {
            val availability = AVAILABILITY.choices.find { it.title == choices[AVAILABILITY.title] }
            val vendor = choices[VENDOR]?.let(::vendorToken)
            // The percent signs also keep the text from being read as a comparison.
            val name = search.ifEmpty { null }?.let { "display_name:${SrqlText.quoted("%$it%")}" }
            val filters = availability?.tokens.orEmpty() + listOfNotNull(vendor, name)
            return (listOf("in:camera_sources") + filters + "sort:display_name:asc").joinToString(" ")
        }

    /** A null [title] takes the choice of the group back. */
    fun choosing(group: Group, title: String?): CameraQuery =
        copy(choices = if (title == null) choices - group.title else choices + (group.title to title))

    fun searching(typed: String): CameraQuery = copy(search = typed.replace(LINE_BREAK, " ").trim())

    companion object {
        const val PAGE_SIZE = 50
        const val EMPTY_TEXT = "No cameras match."

        val AVAILABILITY = Group(
            "Availability",
            listOf(
                Choice("Available", "availability:(${AVAILABLE_CAMERA_STATES.joinToString(",")})"),
                // As the web counts: every other camera, also one that is missing or has no state.
                Choice("Unavailable", AVAILABLE_CAMERA_STATES.map { "!availability:$it" }),
                Choice("Degraded", "availability:degraded"),
                Choice("Missing", "availability:missing"),
            ),
        )
        private const val VENDOR = "Vendor"
        private val LINE_BREAK = Regex("[\n\u000B\u000C\r\u0085\u2028\u2029]+")

        /** Only the server knows all vendors, so the choices are those the user has seen. */
        fun vendors(seen: Collection<String>) =
            Group(VENDOR, seen.distinct().sorted().map { Choice(it, vendorToken(it)) })

        private fun vendorToken(vendor: String) = "vendor:${SrqlText.quoted(vendor)}"
    }
}
