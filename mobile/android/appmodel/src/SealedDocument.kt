package com.serviceradar.mobile.appmodel

import java.security.GeneralSecurityException
import javax.crypto.BadPaddingException
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.withContext

/**
 * Encrypts [document] with AES-GCM. The bytes are bound to [name], so one document's
 * bytes are of no use in place of another's.
 *
 * [key] returns the same key each time, or a new one when the old one is lost.
 */
class SealedDocument(
    private val document: Document,
    private val name: String,
    private val io: CoroutineDispatcher,
    private val key: () -> SecretKey,
) : Document {
    /** Returns null also when no key can open the bytes any more. */
    override suspend fun read(): ByteArray? {
        val sealed = document.read() ?: return null
        if (sealed.size <= IV_BYTES) return null
        return withContext(io) {
            try {
                val iv = GCMParameterSpec(TAG_BITS, sealed, 0, IV_BYTES)
                cipher { init(Cipher.DECRYPT_MODE, key(), iv) }.doFinal(sealed, IV_BYTES, sealed.size - IV_BYTES)
            } catch (_: BadPaddingException) {
                null
            }
        }
    }

    override suspend fun write(bytes: ByteArray) = document.write(
        withContext(io) {
            // The Keystore accepts only an IV it chose itself.
            val cipher = cipher { init(Cipher.ENCRYPT_MODE, key()) }
            if (cipher.iv.size != IV_BYTES) throw GeneralSecurityException("unexpected IV size")
            cipher.iv + cipher.doFinal(bytes)
        },
    )

    override suspend fun delete() = document.delete()

    private fun cipher(init: Cipher.() -> Unit): Cipher =
        Cipher.getInstance("AES/GCM/NoPadding").apply(init).apply { updateAAD(name.toByteArray()) }

    private companion object {
        const val IV_BYTES = 12
        const val TAG_BITS = 128
    }
}
