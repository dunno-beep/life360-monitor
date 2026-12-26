package com.you.life360monitor

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean

internal fun updateBannerText(installed: Int, offered: Int): String {
    val comparison = when {
        offered > installed -> "offered > installed"
        offered == installed -> "offered == installed"
        else -> "offered < installed"
    }
    return "Update $offered available — installed $installed, offered $offered, comparison $comparison"
}

object Updater {
    const val ACTION_INSTALL_RESULT = "com.you.life360monitor.INSTALL_RESULT"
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
        if (remote <= mine) {
            say(ctx, if (manual) "up to date — installed $mine, offered $remote, comparison offered <= installed" else "")
            return
        }
        say(ctx, updateBannerText(mine, remote))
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

    fun sayText(msg: String) {
        if (msg.isEmpty()) return
        val w = RelayService.webView ?: return
        w.post { w.evaluateJavascript("window.__upd && window.__upd(" + JSONObject.quote(msg) + ")", null) }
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
        val installer = ctx.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setSize(bytes.size.toLong())
        val sessionId = installer.createSession(params)
        val session = installer.openSession(sessionId)
        try {
            session.openWrite("base.apk", 0, bytes.size.toLong()).use { out ->
                out.write(bytes)
                out.flush()
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
            val resultIntent = Intent(ctx, InstallResultReceiver::class.java)
                .setAction(ACTION_INSTALL_RESULT)
            val pending = PendingIntent.getBroadcast(ctx, sessionId, resultIntent, flags)
            session.commit(pending.intentSender)
        } catch (e: Exception) {
            try { session.abandon() } catch (x: Exception) {}
            throw e
        } finally {
            try { session.close() } catch (e: Exception) {}
        }
    }

    private fun say(ctx: Activity, msg: String) {
        sayText(msg)
    }
}

class InstallResultReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        if (intent.action != Updater.ACTION_INSTALL_RESULT) return
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val confirm = if (Build.VERSION.SDK_INT >= 33) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_INTENT) as? Intent
                }
                if (confirm != null) {
                    confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    try { ctx.startActivity(confirm) } catch (e: Exception) {}
                }
            }
            PackageInstaller.STATUS_SUCCESS -> Updater.sayText("update installed")
            else -> {
                val msg = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: status.toString()
                Updater.sayText("install failed: $msg")
            }
        }
    }
}
