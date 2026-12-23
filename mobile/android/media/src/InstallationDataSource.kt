package com.serviceradar.mobile.media

import androidx.media3.common.C
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import java.io.EOFException
import java.io.IOException

/** Reads only from the server that [playlist] is on, and always from the start of a file. */
internal class InstallationDataSource(private val http: DataSource, private val playlist: () -> String) :
    DataSource by http {
    override fun open(request: DataSpec): Long {
        if (!isSameServer(playlist(), request.uri.toString())) throw IOException("an address outside the installation")
        // The installation refuses requests for a part of a file. The player makes one to go on after a break.
        val length = http.open(request.buildUpon().setPosition(0).setLength(C.LENGTH_UNSET.toLong()).build())
        skip(request.position)
        return if (length == C.LENGTH_UNSET.toLong()) length else length - request.position
    }

    private fun skip(count: Long) {
        val unused = ByteArray(SKIP_BYTES)
        var left = count
        while (left > 0) {
            val read = http.read(unused, 0, minOf(left, SKIP_BYTES.toLong()).toInt())
            if (read == C.RESULT_END_OF_INPUT) throw EOFException()
            left -= read
        }
    }

    private companion object {
        const val SKIP_BYTES = 16 * 1024
    }
}
