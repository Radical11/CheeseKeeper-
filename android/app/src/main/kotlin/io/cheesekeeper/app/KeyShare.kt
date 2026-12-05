package io.cheesekeeper.app

import android.os.Build
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.security.keystore.KeyGenParameterSpec
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory

/**
 * The phone's key share: an HMAC-SHA256 key generated inside the Android
 * Keystore (StrongBox secure element when the phone has one, otherwise the
 * TEE). It never leaves the hardware; the app can only ask for MACs, and
 * only while the phone is unlocked (Android 9+).
 */
@android.annotation.TargetApi(Build.VERSION_CODES.M)
object KeyShare {
    class Missing(msg: String) : Exception(msg)
    class Locked(msg: String) : Exception(msg)

    private const val STORE = "AndroidKeyStore"

    private fun store(): KeyStore = KeyStore.getInstance(STORE).apply { load(null) }

    private fun key(alias: String): SecretKey =
        (store().getKey(alias, null) as? SecretKey) ?: throw Missing("no key share $alias")

    /** Creates the key if needed; returns "strongbox", "tee" or "software". */
    fun ensure(alias: String): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) throw Missing("Android 6+ needed")
        if (!store().containsAlias(alias)) generate(alias)
        return level(alias)
    }

    private fun generate(alias: String) {
        val attempts = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            listOf(true to true, false to true, false to false) // (strongBox, unlockedOnly)
        } else {
            listOf(false to false)
        }
        var last: Exception? = null
        for ((strongBox, unlocked) in attempts) {
            try {
                val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                    .setDigests(KeyProperties.DIGEST_SHA256)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    spec.setIsStrongBoxBacked(strongBox)
                    spec.setUnlockedDeviceRequired(unlocked)
                }
                val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, STORE)
                gen.init(spec.build())
                gen.generateKey()
                return
            } catch (e: Exception) {
                // StrongBoxUnavailableException (no secure element), or a
                // keystore that rejects the unlocked-device flag: next option.
                if (e.javaClass.simpleName != "StrongBoxUnavailableException") last = e
                try { store().deleteEntry(alias) } catch (_: Exception) {}
            }
        }
        throw last ?: Missing("could not create the key share")
    }

    /** "strongbox", "tee" or "software": where the key lives. */
    @Suppress("DEPRECATION")
    fun level(alias: String): String {
        val k = key(alias)
        val info = SecretKeyFactory.getInstance(k.algorithm, STORE).getKeySpec(k, KeyInfo::class.java) as KeyInfo
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            when (info.securityLevel) {
                KeyProperties.SECURITY_LEVEL_STRONGBOX -> "strongbox"
                KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> "tee"
                KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE -> "tee"
                else -> "software"
            }
        } else {
            if (info.isInsideSecureHardware) "tee" else "software"
        }
    }

    fun mac(alias: String, data: ByteArray): ByteArray {
        val k = key(alias)
        try {
            val m = Mac.getInstance("HmacSHA256")
            m.init(k)
            return m.doFinal(data)
        } catch (e: KeyPermanentlyInvalidatedException) {
            throw Missing("key share invalidated")
        } catch (e: UserNotAuthenticatedException) {
            throw Locked("unlock the phone first")
        } catch (e: java.security.InvalidKeyException) {
            // Keys created with setUnlockedDeviceRequired refuse to work while
            // the screen is locked.
            throw Locked("unlock the phone first")
        }
    }

    fun delete(alias: String) {
        val s = store()
        if (s.containsAlias(alias)) s.deleteEntry(alias)
    }
}
