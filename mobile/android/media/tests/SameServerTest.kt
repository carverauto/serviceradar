package com.serviceradar.mobile.media

import org.junit.Assert.assertEquals
import org.junit.Test

class SameServerTest {
    @Test
    fun `a playlist reaches only the server it came from`() {
        val playlist = "https://host01.example.com/api/playlist.m3u8?media_token=t"
        val cases = mapOf(
            "https://host01.example.com/api/blocks/1/init?media_token=t" to true,
            "https://HOST01.example.com:443/other" to true,
            "http://host01.example.com/api/blocks/1/init" to false,
            "https://host01.example.com:8443/api/blocks/1/init" to false,
            "https://host02.example.com/api/blocks/1/init" to false,
            "https://host01.example.com@host02.example.com/init" to false,
            "https://host01.example.com.host02.example.com/init" to false,
            "file:///data/secret" to false,
            "https://host01.example.com/a b" to false,
        )
        assertEquals(cases, cases.mapValues { (address, _) -> isSameServer(playlist, address) })
    }
}
