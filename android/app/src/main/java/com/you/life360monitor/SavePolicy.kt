package com.you.life360monitor

import java.io.File
import java.io.IOException

object SavePolicy {
    const val MAX_WAV_BYTES = 8 * 1024 * 1024

    fun safeName(name: String, fallback: String): String {
        val base = name.substringAfterLast('/').substringAfterLast('\\').trim()
        val cleaned = base.replace(Regex("[^A-Za-z0-9._-]"), "_").trim('.')
        return cleaned.ifEmpty { fallback }
    }

    fun folderFor(mime: String, requested: String? = null): String {
        val m = mime.trim().lowercase()
        val req = requested?.trim()?.lowercase()
        return when {
            m.startsWith("application/json") || m.startsWith("text/") -> "exports"
            m.startsWith("image/") -> "pics"
            m == "audio/wav" || m == "audio/x-wav" || m == "audio/wave" -> "clips"
            req == "clips" -> "clips"
            req == "pics" -> "pics"
            req == "exports" -> "exports"
            else -> "exports"
        }
    }

    fun isJpeg(b: ByteArray): Boolean {
        if (b.size < 5) return false
        fun u(i: Int) = b[i].toInt() and 0xFF
        return u(0) == 0xFF && u(1) == 0xD8 && u(b.size - 2) == 0xFF && u(b.size - 1) == 0xD9
    }

    fun isWav(b: ByteArray): Boolean {
        if (b.size <= 44) return false
        fun ascii(off: Int) = String(b, off, 4, Charsets.US_ASCII)
        fun u16(off: Int): Int = (b[off].toInt() and 0xFF) or ((b[off + 1].toInt() and 0xFF) shl 8)
        fun u32(off: Int): Long =
            (b[off].toLong() and 0xFF) or
                ((b[off + 1].toLong() and 0xFF) shl 8) or
                ((b[off + 2].toLong() and 0xFF) shl 16) or
                ((b[off + 3].toLong() and 0xFF) shl 24)
        if (ascii(0) != "RIFF" || ascii(8) != "WAVE") return false
        var off = 12
        var fmtOk = false
        while (off + 8 <= b.size) {
            val id = ascii(off)
            val len = u32(off + 4)
            off += 8
            if (len < 0 || off + len > b.size) return false
            if (id == "fmt ") {
                if (len < 16) return false
                if (u16(off) != 1 || u16(off + 14) != 16) return false
                fmtOk = true
            }
            if (id == "data") return fmtOk && len > 0 && off + len <= b.size
            off += len.toInt() + (len.toInt() and 1)
        }
        return false
    }

    @Throws(IOException::class)
    fun writeFile(root: File, sub: String, name: String, bytes: ByteArray): File {
        val safeSub = if (sub.matches(Regex("[A-Za-z0-9_-]+"))) sub else "exports"
        val base = root
        val dir = File(base, safeSub)
        if (!base.exists() && !base.mkdirs()) throw IOException("Cannot create $base")
        if (!dir.exists() && !dir.mkdirs()) throw IOException("Cannot create $dir")
        val f = File(dir, safeName(name, "file.bin"))
        if (!f.canonicalPath.startsWith(base.canonicalPath + File.separator)) {
            throw IOException("Path escapes download directory")
        }
        f.outputStream().use { out ->
            out.write(bytes)
            out.flush()
        }
        if (f.length() != bytes.size.toLong()) throw IOException("Short write for ${f.name}")
        return f
    }
}
