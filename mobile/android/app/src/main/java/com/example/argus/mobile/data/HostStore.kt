package com.example.argus.mobile.data

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.GeneralSecurityException
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.SerializationException
import kotlinx.serialization.builtins.ListSerializer

/** Encrypts and decrypts bearer tokens. Split out so the storage format is independent of the key source. */
interface TokenCipher {
    /** Returns an opaque, storable string. [context] is bound to the ciphertext (authenticated, not secret). */
    fun encrypt(plaintext: String, context: String): String

    /** Returns the plaintext, or null when the value cannot be decrypted with the current key. */
    fun decrypt(stored: String, context: String): String?
}

/**
 * AES-256-GCM with a key generated inside the Android Keystore. The key material never leaves
 * the Keystore (hardware-backed where the device supports it) and cannot be exported, so the
 * values written to `SharedPreferences` are useless without this device.
 *
 * Stored form: Base64( version(1) || iv(12) || ciphertext+tag ). The host id is passed as GCM
 * associated data, so a token blob cannot be moved under another host's entry.
 */
class KeystoreTokenCipher(private val keyAlias: String = DEFAULT_KEY_ALIAS) : TokenCipher {

    override fun encrypt(plaintext: String, context: String): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey()) // The Keystore supplies a fresh random IV.
        cipher.updateAAD(context.toByteArray(Charsets.UTF_8))
        val ciphertext = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv
        check(iv.size == IV_LENGTH_BYTES) { "Unexpected GCM IV length ${iv.size}" }
        return Base64.encodeToString(byteArrayOf(FORMAT_VERSION) + iv + ciphertext, Base64.NO_WRAP)
    }

    override fun decrypt(stored: String, context: String): String? {
        return try {
            val blob = Base64.decode(stored, Base64.NO_WRAP)
            if (blob.size <= 1 + IV_LENGTH_BYTES || blob[0] != FORMAT_VERSION) return null
            val key = existingKey() ?: return null
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                key,
                GCMParameterSpec(TAG_LENGTH_BITS, blob, 1, IV_LENGTH_BYTES),
            )
            cipher.updateAAD(context.toByteArray(Charsets.UTF_8))
            val plaintext = cipher.doFinal(blob, 1 + IV_LENGTH_BYTES, blob.size - 1 - IV_LENGTH_BYTES)
            String(plaintext, Charsets.UTF_8)
        } catch (_: GeneralSecurityException) {
            null // Wrong key, tampered value, or the key was invalidated: treat as "no token".
        } catch (_: IllegalArgumentException) {
            null // Not Base64.
        }
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    private fun existingKey(): SecretKey? = keyStore().getKey(keyAlias, null) as? SecretKey

    @Synchronized
    private fun getOrCreateKey(): SecretKey {
        existingKey()?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(keyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(KEY_SIZE_BITS)
                .build(),
        )
        return generator.generateKey()
    }

    companion object {
        const val DEFAULT_KEY_ALIAS = "argus.host-tokens.v1"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val KEY_SIZE_BITS = 256
        private const val IV_LENGTH_BYTES = 12
        private const val TAG_LENGTH_BITS = 128
        private const val FORMAT_VERSION: Byte = 1
    }
}

/**
 * Paired hosts. Metadata (`PairedHost`, no secrets) is stored as JSON in `SharedPreferences`;
 * each host's bearer token is stored only in encrypted form (see [KeystoreTokenCipher]).
 * A plaintext token is never written to disk.
 */
class HostStore(
    private val preferences: SharedPreferences,
    private val cipher: TokenCipher = KeystoreTokenCipher(),
) {
    constructor(context: Context) : this(
        context.applicationContext.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE),
    )

    private val _hosts = MutableStateFlow(readHosts())

    /** Paired hosts in the order they were added. */
    val hosts: StateFlow<List<PairedHost>> = _hosts.asStateFlow()

    fun host(id: String): PairedHost? = _hosts.value.firstOrNull { it.id == id }

    /**
     * Adds a pairing. A host with the same certificate fingerprint is the same machine, so it is
     * replaced (keeping its id) rather than listed twice. Returns the stored host.
     *
     * Throws [java.security.GeneralSecurityException] when the token cannot be encrypted; in that
     * case nothing is stored.
     */
    @Synchronized
    fun save(host: PairedHost, token: String): PairedHost {
        val current = _hosts.value
        val existing = current.firstOrNull { it.fingerprint == host.fingerprint }
        val stored = if (existing != null) host.copy(id = existing.id) else host
        val encryptedToken = cipher.encrypt(token, context = stored.id)
        val updated = if (existing != null) {
            current.map { if (it.id == existing.id) stored else it }
        } else {
            current + stored
        }
        preferences.edit()
            .putString(KEY_HOSTS, SyncJson.encodeToString(hostListSerializer, updated))
            .putString(tokenKey(stored.id), encryptedToken)
            .apply()
        _hosts.value = updated
        return stored
    }

    /** Decrypts the bearer token for [hostId]; null when missing or no longer decryptable. */
    fun token(hostId: String): String? {
        val stored = preferences.getString(tokenKey(hostId), null) ?: return null
        return cipher.decrypt(stored, context = hostId)
    }

    @Synchronized
    fun remove(hostId: String) {
        val updated = _hosts.value.filterNot { it.id == hostId }
        preferences.edit()
            .putString(KEY_HOSTS, SyncJson.encodeToString(hostListSerializer, updated))
            .remove(tokenKey(hostId))
            .apply()
        _hosts.value = updated
    }

    private fun readHosts(): List<PairedHost> {
        val json = preferences.getString(KEY_HOSTS, null) ?: return emptyList()
        return try {
            SyncJson.decodeFromString(hostListSerializer, json)
        } catch (_: SerializationException) {
            emptyList()
        }
    }

    private fun tokenKey(hostId: String) = "$KEY_TOKEN_PREFIX$hostId"

    companion object {
        const val PREFERENCES_NAME = "argus_hosts"
        private const val KEY_HOSTS = "paired_hosts"
        private const val KEY_TOKEN_PREFIX = "token."
        private val hostListSerializer = ListSerializer(PairedHost.serializer())
    }
}
