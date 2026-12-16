package com.you.life360monitor

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.File

object Saver {
    fun save(ctx: Context, name: String, bytes: ByteArray, mime: String, sub: String): Uri? {
        return try {
            val folder = SavePolicy.folderFor(mime, sub)
            val fallback = when (folder) {
                "clips" -> "clip.wav"
                "pics" -> "photo.jpg"
                else -> "export.bin"
            }
            val safe = SavePolicy.safeName(name, fallback)
            if (Build.VERSION.SDK_INT >= 29) {
                val cv = ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, safe)
                    put(MediaStore.MediaColumns.MIME_TYPE, mime)
                    put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/life360/" + folder)
                }
                val uri = ctx.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv)
                if (uri == null) return null
                val out = ctx.contentResolver.openOutputStream(uri)
                if (out == null) {
                    ctx.contentResolver.delete(uri, null, null)
                    return null
                }
                try {
                    out.use { it.write(bytes) }
                } catch (e: Exception) {
                    ctx.contentResolver.delete(uri, null, null)
                    return null
                }
                uri
            } else {
                val root = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "life360")
                val f = SavePolicy.writeFile(root, folder, safe, bytes)
                Uri.fromFile(f)
            }
        } catch (e: Exception) { null }
    }
}
