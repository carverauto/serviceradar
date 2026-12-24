package com.serviceradar.mobile.dashboards

import java.io.File

/** Answers of the server, invented after the wire contract. */
object Documents {
    private val directory = File("android/dashboards/tests/documents")

    /** By name, without the ".json". */
    val all: Map<String, ByteArray> by lazy {
        checkNotNull(directory.listFiles()).associate { it.nameWithoutExtension to it.readBytes() }
    }

    fun read(name: String): ByteArray = all.getValue(name)
}
