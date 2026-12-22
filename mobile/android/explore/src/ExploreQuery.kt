package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.TimeRange

/** What a link from another screen narrows a list to: rows whose [key] has one of [values]. */
data class Scope(val key: String, val values: List<String>) {

    val label: String
        get() = (if (key == "trace_id") "Trace: " else "Device: ") + values.first()

    internal val token: String
        get() {
            val quoted = values.map(SrqlText::quoted)
            return "$key:" + (quoted.singleOrNull() ?: quoted.joinToString(",", "(", ")"))
        }

    companion object {
        /** The rows of one device. [names] are its other names. Null for a list that has nothing of a device. */
        fun device(list: ExploreList, uid: String, names: List<String>): Scope? = when (list) {
            // The warehouse compares exactly, and knows no other names of a device.
            ExploreList.EVENTS -> Scope("device_uid", (listOf(uid) + names).distinct())

            ExploreList.ALERTS -> Scope("device_uid", listOf(uid))

            ExploreList.LOGS, ExploreList.FLOWS -> Scope("device_id", listOf(uid))

            ExploreList.DEVICES, ExploreList.TRACES, ExploreList.METRICS -> null
        }

        /** The logs of one trace. */
        fun trace(id: String) = Scope("trace_id", listOf(id))

        /** Returns null when [token] narrows to nothing. */
        internal fun read(token: String): Scope? {
            val value = token.substringAfter(':', "")
            val values = (SrqlText.entries(value) ?: listOf(value)).map { SrqlText.unquoted(it) ?: return null }
            return if (values.isEmpty()) null else Scope(SrqlText.key(token), values)
        }
    }
}

/**
 * The query of a list as chips and a search field show it.
 *
 * [choices] has the title of the choice for each group that has one. [search] is empty or as [clean]
 * returns it.
 */
data class ExploreQuery(
    val list: ExploreList,
    val scope: Scope? = null,
    val choices: Map<String, String> = list.defaultChoices,
    val search: String = "",
    val time: TimeRange? = list.defaultTime,
) {
    init {
        require(scope == null || (scope.key in list.scopes && scope.values.isNotEmpty())) { "$list has no such scope" }
        require((time == null) == (list.defaultTime == null)) { "$list with the time $time" }
        require(search == clean(list, search)) { "the search text is not clean" }
    }

    private val chosen: List<Choice> =
        list.groups.mapNotNull { group ->
            choices[group.title]?.let { title -> group.choices.first { it.title == title } }
        }

    /** What the server gets. */
    val text: String
        get() = tokens().joinToString(" ")

    private fun tokens(): List<String> = listOf("in:${list.entity}") +
        listOfNotNull(scope?.token) +
        chosen.flatMap { it.tokens } +
        listOfNotNull(
            searchToken(list, search),
            time?.let { "time:${it.code}" },
            chosen.firstNotNullOfOrNull { it.sort } ?: list.sort,
        )

    /** A null [title] takes the choice of the group back. */
    fun choosing(group: Group, title: String?): ExploreQuery =
        copy(choices = if (title == null) choices - group.title else choices + (group.title to title))

    /** The query for what the user [typed], or null when it cannot be searched for. */
    fun searching(typed: String): ExploreQuery? {
        val search = clean(list, typed)
        return if (search.isNotEmpty() && searchToken(list, search) == null) null else copy(search = search)
    }

    /** What to say below the search field while the user has [typed] this. */
    fun hint(typed: String): String? =
        list.search.hint.takeIf { !list.search.hintsOnlyOnMistake || searching(typed) == null }

    companion object {
        private val LINE_BREAK = Regex("[\n\u000B\u000C\r\u0085\u2028\u2029]+")

        /**
         * The chips for [text], or null when they cannot show all of it. The query is then the user's
         * own, and nobody changes it.
         */
        fun read(list: ExploreList, text: String): ExploreQuery? {
            val tokens = SrqlText.tokens(text)
            val left = tokens.toMutableSet()
            val choices = mutableMapOf<String, String>()
            for (group in list.groups) {
                val choice = group.choices.find { left.containsAll(it.tokens + listOfNotNull(it.sort)) } ?: continue
                left -= choice.tokens.toSet() + setOfNotNull(choice.sort)
                choices[group.title] = choice.title
            }
            val time = TimeRange.entries.find { "time:${it.code}" in left }
            left -= setOf("in:${list.entity}", list.sort) + setOfNotNull(time?.let { "time:${it.code}" })
            if ((time == null) != (list.defaultTime == null)) return null

            var scope: Scope? = null
            var search = ""
            for (token in left) {
                if (SrqlText.key(token) in list.scopes) {
                    scope = Scope.read(token) ?: return null
                } else {
                    search = searchText(list, token) ?: return null
                }
            }
            val query = ExploreQuery(list, scope, choices, search, time)
            // What is there twice, is missing or is written in another way was not noticed above.
            return query.takeIf { it.tokens().sorted() == tokens.sorted() }
        }

        private fun clean(list: ExploreList, typed: String): String =
            list.search.clean(typed.replace(LINE_BREAK, " ").trim())

        private fun searchToken(list: ExploreList, search: String): String? =
            if (search.isEmpty()) null else list.search.token(search)

        /** The search text that is written as [token]. */
        private fun searchText(list: ExploreList, token: String): String? {
            val value = SrqlText.value(token) ?: return null
            return listOf(value, value.removeSurrounding("%")).find {
                it.isNotEmpty() && it == clean(list, it) && searchToken(list, it) == token
            }
        }
    }
}
