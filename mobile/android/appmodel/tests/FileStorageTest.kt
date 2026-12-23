package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Tokens
import java.io.File
import java.time.Instant
import java.util.UUID
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class FileStorageTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val root by lazy { File(folder.root, "installations") }
    private var key = newKey()
    private val id = UUID.randomUUID()
    private val otherId = UUID.randomUUID()

    private fun newKey(): SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

    /** What the app sees after a start. */
    private fun storage() = FileStorage(root, Dispatchers.IO) { key }

    private fun tokens(id: UUID) = TokenDocument(storage().tokens(id))

    private fun files() = root.walk().filter { it.isFile }.toList()

    private suspend fun signIn(id: UUID, name: String, refreshToken: String? = "refresh-$name") =
        tokens(id).save(Tokens("access-$name", refreshToken, Instant.ofEpochSecond(1_000)))

    @Test
    fun tokensSurviveARestart() = runBlocking {
        signIn(id, "a")
        signIn(otherId, "b", refreshToken = null)
        val first = checkNotNull(tokens(id).load())
        assertEquals("access-a", first.accessToken)
        assertEquals("refresh-a", first.refreshToken)
        assertEquals(Instant.ofEpochSecond(1_000), first.expiresAt)
        assertNull(checkNotNull(tokens(otherId).load()).refreshToken)

        tokens(id).clear()
        assertNull(tokens(id).load())
        assertNotNull(tokens(otherId).load())
    }

    @Test
    fun noFileShowsASecret() = runBlocking {
        signIn(id, "a")
        storage().pendingSignIn.write("verifier-1".toByteArray())
        assertEquals(2, files().size)
        for (file in files()) {
            val text = file.readBytes().toString(Charsets.ISO_8859_1)
            assertFalse(file.name, listOf("access-a", "refresh-a", "verifier-1").any { it in text })
        }
    }

    @Test
    fun tokensThatCannotBeOpenedAnyMoreAreGone() = runBlocking {
        signIn(id, "a")
        val file = files().single()
        val sealed = file.readBytes()

        val damaged = sealed.copyOf().also { it[it.lastIndex] = (it.last() + 1).toByte() }
        for (bytes in listOf(damaged, sealed.copyOf(5), ByteArray(0))) {
            file.writeBytes(bytes)
            assertNull("${bytes.size} bytes", tokens(id).load())
        }
        file.writeBytes(sealed)
        assertNotNull(tokens(id).load())
        key = newKey()
        assertNull(tokens(id).load())
        // The phone can be used again.
        signIn(id, "b")
        assertEquals("access-b", tokens(id).load()?.accessToken)
    }

    @Test
    fun theTokensOfOneInstallationDoNotOpenAsThoseOfAnother() = runBlocking {
        signIn(id, "a")
        val file = files().single()
        file.copyTo(File(file.parentFile, "$otherId"))
        assertNull(tokens(otherId).load())
    }

    @Test
    fun onlyTheCacheOfOneInstallationIsDeleted() = runBlocking {
        signIn(id, "a")
        val caches = listOf(id, otherId).map { File(storage().cacheDirectory(it), "devices/page.json") }
        caches.forEach { it.apply { parentFile.mkdirs() }.writeText("{}") }
        storage().deleteCache(id)
        storage().deleteCache(UUID.randomUUID())
        assertEquals(listOf(false, true), caches.map { it.exists() })
        assertNotNull(tokens(id).load())
    }

    @Test
    fun everythingCanBeDeletedAndWrittenAgain() = runBlocking {
        signIn(id, "a")
        storage().registry.write(Registry().encode())
        storage().deleteEverything()
        assertTrue(files().isEmpty())
        assertNull(storage().registry.read())
        signIn(id, "b")
        assertNotNull(tokens(id).load())
    }
}
