package com.you.life360monitor

import android.app.Activity
import android.content.Intent
import android.net.Uri
import androidx.core.content.FileProvider
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean

object Updater {
    private const val REL = "https://github.com/dunno-beep/life360-monitor/releases/download/latest/"
    private const val APK_CAP = 60 * 1024 * 1024
    private val busy = AtomicBoolean(false)

    private fun local(ctx: Activity): Int = try {
        ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionCode
    } catch (e: Exception) { 0 }

    fun check(ctx: Activity, manual: Boolean) {
        if (!busy.compareAndSet(false, true)) { say(ctx, "update already running"); return }
        Thread {
            try { run(ctx, manual) } catch (e: Exception) { say(ctx, "update failed: " + e.message) }
            finally { busy.set(false) }
        }.start()
    }

    private fun run(ctx: Activity, manual: Boolean) {
        val mine = local(ctx)
        say(ctx, "checking (build $mine)…")
        val remote = String(fetch(REL + "version.txt", 64 * 1024), Charsets.UTF_8).trim().toIntOrNull()
            ?: throw IllegalStateException("bad version file")
        if (remote <= mine) { say(ctx, if (manual) "up to date ($mine)" else ""); return }
        say(ctx, "downloading build $remote…")
        val bytes = fetch(REL + "life360-monitor.apk", APK_CAP)
        if (bytes.size < 1024 * 1024) throw IllegalStateException("suspicious size ${bytes.size}")
        val want = String(fetch(REL + "life360-monitor.apk.sha256", 1024), Charsets.UTF_8)
            .trim().split(Regex("\\s+")).first().lowercase()
        val got = java.security.MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }
        if (want != got) throw IllegalStateException("hash mismatch")
        install(ctx, bytes)
        say(ctx, "got ${bytes.size / 1024}k - confirm install")
    }

    private fun fetch(url: String, cap: Int): ByteArray {
        val c = URL(url).openConnection() as HttpURLConnection
        c.connectTimeout = 15_000
        c.readTimeout = 30_000
        c.instanceFollowRedirects = true
        c.setRequestProperty("User-Agent", "Monitor")
        try {
            if (c.responseCode != 200) throw IllegalStateException("HTTP ${c.responseCode}")
            val declared = c.contentLength
            if (declared > cap) throw IllegalStateException("too big")
            val out = ByteArrayOutputStream()
            var total = 0
            c.inputStream.use { i ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = i.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > cap) throw IllegalStateException("too big")
                    out.write(buf, 0, n)
                }
            }
            if (declared > 0 && total != declared) throw IllegalStateException("short read $total/$declared")
            return out.toByteArray()
        } finally { c.disconnect() }
    }

    private fun install(ctx: Activity, bytes: ByteArray) {
        val dir = File(ctx.filesDir, "upd").apply { mkdirs() }
        dir.listFiles()?.forEach { it.delete() }
        val f = File(dir, "monitor.apk")
        f.writeBytes(bytes)
        val uri: Uri = FileProvider.getUriForFile(ctx, ctx.packageName + ".files", f)
        ctx.startActivity(Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun say(ctx: Activity, msg: String) {
        if (msg.isEmpty()) return
        val w = RelayService.webView ?: return
        w.post { w.evaluateJavascript("window.__upd && window.__upd(" + JSONObject.quote(msg) + ")", null) }
    }
}
