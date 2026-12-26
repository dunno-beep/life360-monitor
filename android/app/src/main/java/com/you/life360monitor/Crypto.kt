package com.you.life360monitor

import java.util.Base64
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object Crypto {
    private val master: ByteArray =
        MessageDigest.getInstance("SHA-256").digest(BuildConfig.TOKEN.toByteArray())
    private val rng = SecureRandom()
    private val window = 1_000_000_000L

    @Volatile private var upCount = 0L
    private val downSeen = LongArray(4)
    private var prefs: android.content.SharedPreferences? = null

    fun loadSeen(p: android.content.SharedPreferences) {
        prefs = p
        upCount = maxOf(p.getLong("mup", 0L), System.currentTimeMillis())
        for (i in 0..3) downSeen[i] = p.getLong("mseen" + i, 0L)
    }

    @Synchronized
    private fun saveSeen() {
        val p = prefs ?: return
        CounterCommit.stage(p) { e ->
            e.putLong("mup", upCount)
            for (i in 0..3) e.putLong("mseen" + i, downSeen[i])
        }
    }

    private fun derive(dir: Byte, n: Long): ByteArray {
        val salt = ByteBuffer.allocate(9).put(dir).putLong(n).array()
        val mac = Mac.getInstance("HmacSHA256")
        // HKDF-Extract: PRK = HMAC(key = salt, msg = IKM)
        mac.init(SecretKeySpec(salt, "HmacSHA256"))
        val prk = mac.doFinal(master)
        // HKDF-Expand, single 32-byte block: HMAC(key = PRK, msg = info || 0x01)
        mac.init(SecretKeySpec(prk, "HmacSHA256"))
        return mac.doFinal("l360.v2".toByteArray() + byteArrayOf(1)).copyOf(32)
    }

    @Synchronized
    fun seen(dir: Byte = 0): Long = downSeen[dir.toInt()]

    @Synchronized
    fun seal(plain: String, dir: Byte = 0): String? {
        return try {
            upCount = maxOf(upCount + 1, System.currentTimeMillis())
            val iv = ByteArray(12).also { rng.nextBytes(it) }
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(derive(dir, upCount), "AES"), GCMParameterSpec(128, iv))
            val ct = c.doFinal(plain.toByteArray())
            val out = Base64.getEncoder().encodeToString(ByteBuffer.allocate(9).put(dir).putLong(upCount).array() + iv + ct, Base64.NO_WRAP)
            saveSeen()
            out
        } catch (e: Exception) { null }
    }

    @Synchronized
    fun open(b64: String): String? {
        return try {
            val raw = Base64.getDecoder().decode(b64)
            if (raw.size < 37) return null
            val dir = raw[0]
            if (dir > 3) return null
            val n = ByteBuffer.wrap(raw, 1, 8).long
            val seen = downSeen[dir.toInt()]
            if (n <= seen && seen - n < window) return null
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"),
                   GCMParameterSpec(128, raw.copyOfRange(9, 21)))
            val plain = String(c.doFinal(raw, 21, raw.size - 21))
            downSeen[dir.toInt()] = maxOf(seen, n)
            saveSeen()
            plain
        } catch (e: Exception) { null }
    }

    private fun validBinaryPayload(b: ByteArray): Boolean {
        if (b.size <= 1 || b.size > 4 * 1024 * 1024) return false
        return when (b[0].toInt() and 0xff) {
            1 -> b.size >= 5 && b[1] == 0xFF.toByte() && b[2] == 0xD8.toByte() &&
                b[b.size - 2] == 0xFF.toByte() && b[b.size - 1] == 0xD9.toByte()
            0 -> (b.size - 1) % 2 == 0
            else -> false
        }
    }

    @Synchronized
    fun openBinary(raw: ByteArray): ByteArray? {
        return try {
            if (raw.size < 38 || raw.size > 4 * 1024 * 1024 + 64) return null
            val dir = raw[0].toInt() and 0xff
            if (dir != 2) return null
            val n = ByteBuffer.wrap(raw, 1, 8).long
            val seen = downSeen[dir]
            if (n <= seen && seen - n < window) return null
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir.toByte(), n), "AES"),
                   GCMParameterSpec(128, raw.copyOfRange(9, 21)))
            val plain = c.doFinal(raw, 21, raw.size - 21)
            if (!validBinaryPayload(plain)) return null
            downSeen[dir] = maxOf(seen, n)
            saveSeen()
            plain
        } catch (e: Exception) { null }
    }

    fun topic(): String {
        val h = MessageDigest.getInstance("SHA-256").digest(BuildConfig.TOKEN.toByteArray())
        return "l360/" + h.take(12).joinToString("") { "%02x".format(it) }
    }
}
