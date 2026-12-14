package com.you.life360monitor

import android.util.Base64
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object RelayCrypto {
    private val master: ByteArray =
        MessageDigest.getInstance("SHA-256").digest(BuildConfig.TOKEN.toByteArray())
    private val rng = SecureRandom()
    private val window = 1_000_000_000L
    private val upSeen = LongArray(4)
    private var prefs: android.content.SharedPreferences? = null

    fun loadSeen(p: android.content.SharedPreferences) {
        prefs = p
        for (i in 0..3) upSeen[i] = p.getLong("seen" + i, 0L)
        if (System.currentTimeMillis() - p.getLong("seenAt", 0L) > 86_400_000L) for (i in 0..3) upSeen[i] = 0L
    }

    @Synchronized
    private fun saveSeen() {
        val p = prefs ?: return
        val e = p.edit()
        for (i in 0..3) e.putLong("seen" + i, upSeen[i])
        e.putLong("seenAt", System.currentTimeMillis()).apply()
    }

    private fun hkdf(salt: ByteArray, info: String): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(salt, "HmacSHA256"))
        val prk = mac.doFinal(master)
        mac.init(SecretKeySpec(prk, "HmacSHA256"))
        return mac.doFinal(info.toByteArray() + byteArrayOf(1)).copyOf(32)
    }

    private fun derive(dir: Byte, n: Long): ByteArray =
        hkdf(ByteBuffer.allocate(9).put(dir).putLong(n).array(), "l360.v2")

    private fun clipKey(name: String): ByteArray = hkdf(("clip:" + name).toByteArray(), "l360.clip")

    @Synchronized
    fun seal(o: String, dir: Byte, n: Long): String? = try {
        val iv = ByteArray(12).also { rng.nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"), GCMParameterSpec(128, iv))
        val ct = c.doFinal(o.toByteArray())
        Base64.encodeToString(ByteBuffer.allocate(9).put(dir).putLong(n).array() + iv + ct, Base64.NO_WRAP)
    } catch (e: Exception) { null }

    @Synchronized
    fun open(b64: String): String? {
        return try {
        val raw = Base64.decode(b64, Base64.NO_WRAP)
        if (raw.size < 37) return null
        val dir = raw[0]
        if (dir > 3) return null
        val n = ByteBuffer.wrap(raw, 1, 8).long
        val seen = upSeen[dir.toInt()]
        if (n <= seen && seen - n <= window) return null
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"),
               GCMParameterSpec(128, raw.copyOfRange(9, 21)))
        val plain = String(c.doFinal(raw, 21, raw.size - 21))
        upSeen[dir.toInt()] = maxOf(seen, n)
        saveSeen()
        plain
        } catch (e: Exception) { null }
    }

    fun openClip(name: String, b: ByteArray): ByteArray? = try {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(clipKey(name), "AES"),
               GCMParameterSpec(128, b.copyOfRange(0, 12)))
        c.doFinal(b, 12, b.size - 12)
    } catch (e: Exception) { null }
}
