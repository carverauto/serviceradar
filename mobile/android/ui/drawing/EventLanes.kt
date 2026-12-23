package com.serviceradar.mobile.ui.drawing

import java.time.Duration

enum class Trouble { CRITICAL, WARNING }

/** What stands beside an entry of the event list. */
sealed interface EventMark {
    /** Still open: a coloured bar runs from the entry up to now. */
    data class Open(val trouble: Trouble) : EventMark

    /** Over, after so much time: a short grey mark. */
    data class Over(val length: Duration) : EventMark

    /** Something that a person or the app did: a dot. */
    data object Action : EventMark
}

/** The bars left of the event list, whose newest entry is the first. The oldest bar is on the left. */
class EventLanes(marks: List<EventMark>) {
    /** The bar of each entry, counted from the left. Null for an entry without one. */
    val lanes: List<Int?>
    val count: Int

    init {
        val open = marks.indices.filter { marks[it] is EventMark.Open }
        // The critical ones first, and the newest of the others.
        val (critical, others) = open.partition { marks[it] == EventMark.Open(Trouble.CRITICAL) }
        val kept = (critical + others).take(MOST).sortedDescending()
        lanes = marks.indices.map { index -> kept.indexOf(index).takeIf { it >= 0 } }
        count = kept.size
    }

    /** The bars that pass the entry on their way up to now. The one of the entry itself starts there. */
    fun passing(index: Int): List<Int> = lanes.drop(index + 1).filterNotNull()

    companion object {
        /** Room for more would leave none for the words. The entries without a bar have a short mark in their colour. */
        const val MOST = 6

        /** The length of the grey mark of something that is over. */
        fun length(time: Duration): Float = (time.seconds / 240f).coerceIn(6f, 30f)
    }
}
