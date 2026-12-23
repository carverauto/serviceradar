package com.serviceradar.mobile.cameras

import java.time.DateTimeException
import java.time.Instant
import java.time.OffsetDateTime
import java.time.temporal.ChronoUnit

/** The server counts the time of recordings in microseconds since 1970. */
internal val Instant.micros: Long
    get() = ChronoUnit.MICROS.between(Instant.EPOCH, this)

internal fun instantOfMicros(micros: Long): Instant = Instant.EPOCH.plus(micros, ChronoUnit.MICROS)

internal fun instantOrNull(text: String): Instant? = try {
    OffsetDateTime.parse(text).toInstant()
} catch (_: DateTimeException) {
    null
}
