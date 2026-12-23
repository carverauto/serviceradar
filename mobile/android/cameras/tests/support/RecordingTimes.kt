package com.serviceradar.mobile.cameras

import java.time.Duration
import java.time.Instant

/** The server counts the time of recordings in microseconds since 1970. */
fun microsOf(time: Instant): Long = time.toEpochMilli() * 1_000

fun timeOf(micros: Long): Instant = Instant.EPOCH + Duration.ofMillis(micros / 1_000)
