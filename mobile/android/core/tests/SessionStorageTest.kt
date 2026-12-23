package com.serviceradar.mobile.core

import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What a session does while the phone cannot read or write its tokens. */
class SessionStorageTest {
    private suspend fun storageFails(call: suspend () -> Unit): Boolean =
        runCatching { call() }.exceptionOrNull() is ApiException.StorageUnavailable

    @Test
    fun tokensThatCannotBeReadAreNotLost() = runTest {
        val phone = Phone(this)
        phone.store.failing = true
        assertTrue(storageFails { phone.session.isSignedIn() })
        assertTrue(storageFails { phone.request() })
        phone.store.failing = false
        phone.request()
    }

    @Test
    fun newTokensAreKeptUntilTheyCanBeStored() = runTest {
        val phone = Phone(this)
        phone.request()
        delay(Phone.EXPIRED_MILLIS)
        phone.store.failing = true
        assertTrue(storageFails { phone.request() })
        // Now the server would refuse the old refresh token.
        delay(AFTER_RETRY_WINDOW)
        assertTrue(storageFails { phone.request() })

        phone.store.failing = false
        phone.request()
        assertEquals(1, phone.server.refreshRequests)
        assertEquals(emptyList<String>(), phone.server.violations)
    }

    @Test
    fun theOldTokenWorksWhileTheNewOneWaitsForStorage() = runTest {
        val phone = Phone(this)
        phone.request()
        delay(Phone.EARLY_MILLIS)
        phone.store.failing = true
        repeat(3) { phone.request() }
        assertEquals(1, phone.server.refreshRequests)
        assertEquals(emptyList<String>(), phone.server.violations)
    }

    @Test
    fun signInKeepsTokensThatCannotBeStored() = runTest {
        val phone = Phone(this, signedIn = false)
        phone.store.failing = true
        assertTrue(storageFails { phone.signIn() })
        assertTrue(storageFails { phone.session.isSignedIn() })
        phone.store.failing = false
        phone.request()
        assertEquals(0, phone.server.refreshRequests)
        assertEquals(emptyList<String>(), phone.server.violations)
    }

    @Test
    fun signOutCanBeRepeatedUntilTheTokensAreRead() = runTest {
        val phone = Phone(this)
        val refreshToken = phone.store.tokens?.refreshToken
        phone.store.failing = true
        assertTrue(storageFails { phone.session.signOut() })
        phone.store.failing = false
        phone.session.signOut()
        assertEquals(refreshToken, phone.server.revokedToken)
        assertNull(phone.store.tokens)
    }

    @Test
    fun signOutDeletesTokensThatCannotBeRead() = runTest {
        val phone = Phone(this)
        phone.store.unreadable = true
        phone.session.signOut()
        assertNull(phone.store.tokens)
        phone.store.unreadable = false
        assertFalse(phone.session.isSignedIn())
    }

    @Test
    fun signOutEndsTheSessionWhenTheStoreCannotBeCleared() = runTest {
        val phone = Phone(this)
        phone.request()
        phone.store.failing = true
        assertTrue(storageFails { phone.session.signOut() })
        assertFalse(phone.server.hasLiveGrant)
        assertFalse(phone.session.isSignedIn())
        phone.store.failing = false
        phone.session.signOut()
        assertNull(phone.store.tokens)
    }

    private companion object {
        val AFTER_RETRY_WINDOW = FakeServer.RETRY_WINDOW.toMillis() + 1_000
    }
}
