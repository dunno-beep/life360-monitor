package com.you.life360monitor

import android.app.Activity
import android.app.AlertDialog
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

internal fun parseChannel(text: String?): Int? {
    if (text == null) return null
    var s = text.replace("\uFEFF", "").trim()
    val dot = s.indexOf('.')
    if (dot >= 0) {
        val frac = s.substring(dot + 1)
        if (frac.isEmpty() || frac.any { it != '0' }) return null
        s = s.substring(0, dot)
    }
    if (s.isEmpty() || s.length > 9 || s.any { it !in '0'..'9' }) return null
    val n = s.toIntOrNull() ?: return null
    return if (n in 1..999_999_999) n else null
}

enum class UpdateTrigger { LAUNCH, RESUME, TIMER, BACKGROUND, MANUAL_CHECK_TAP, CONFIRMATION }

internal enum class UpdateEffect { NONE, CHECK_METADATA, DOWNLOAD_INSTALL }

internal object UpdatePolicy {
    fun effect(trigger: UpdateTrigger, approved: Boolean = false): UpdateEffect = when (trigger) {
        UpdateTrigger.LAUNCH, UpdateTrigger.RESUME, UpdateTrigger.TIMER, UpdateTrigger.BACKGROUND,
        UpdateTrigger.MANUAL_CHECK_TAP -> UpdateEffect.CHECK_METADATA
        UpdateTrigger.CONFIRMATION -> if (approved) UpdateEffect.DOWNLOAD_INSTALL else UpdateEffect.NONE
    }

    fun canInstall(trigger: UpdateTrigger, approved: Boolean, pendingRemote: Int, currentBuild: Int): Boolean =
        trigger == UpdateTrigger.CONFIRMATION && approved && pendingRemote > 0 && pendingRemote > currentBuild
}

internal class UpdateFlow(
    private val currentBuild: Int,
    private val fetch: () -> Int?,
    private val prompt: (Int) -> Unit,
    private val install: () -> Unit
) {
    var pendingRemote = 0
        private set
    var lastOfferedRemote = 0
        private set
    var fetchCalls = 0
        private set
    var promptCalls = 0
        private set
    var installCalls = 0
        private set

    fun run(trigger: UpdateTrigger, approved: Boolean = false) {
        if (trigger == UpdateTrigger.CONFIRMATION && !approved) {
            pendingRemote = 0
            return
        }
        when (UpdatePolicy.effect(trigger, approved)) {
            UpdateEffect.NONE -> return
            UpdateEffect.CHECK_METADATA -> {
                fetchCalls++
                val remote = fetch() ?: return
                if (remote > currentBuild) {
                    pendingRemote = remote
                    if (remote == lastOfferedRemote) return
                    lastOfferedRemote = remote
                    promptCalls++
                    prompt(remote)
                } else {
                    pendingRemote = 0
                }
            }
            UpdateEffect.DOWNLOAD_INSTALL -> {
                if (!UpdatePolicy.canInstall(trigger, approved, pendingRemote, currentBuild)) return
                installCalls++
                pendingRemote = 0
                install()
            }
        }
    }
}

object Updater {
    const val ACTION_INSTALL_RESULT = "com.you.life360monitor.INSTALL_RESULT"
    private const val REL = "https://github.com/dunno-beep/life360-monitor/releases/download/latest/"
    private const val APK_CAP = 60 * 1024 * 1024
    private val busy = AtomicBoolean(false)

    @Volatile
    private var pendingRemote = 0
    @Volatile
    private var offeredRemote = 0

    private fun local(ctx: Activity): Int = try {
        ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionCode
    } catch (e: Exception) { 0 }

    fun check(ctx: Activity, trigger: UpdateTrigger) {
        if (UpdatePolicy.effect(trigger) != UpdateEffect.CHECK_METADATA) return
        if (!busy.compareAndSet(false, true)) { say(ctx, "update already running"); return }
        Thread {
            try { checkMetadata(ctx) } catch (e: Exception) { say(ctx, "update failed: " + e.message) }
            finally { busy.set(false) }
        }.start()
    }

    private fun checkMetadata(ctx: Activity) {
        val mine = local(ctx)
        say(ctx, "checking (build $mine)…")
        val remote = parseChannel(String(fetch(REL + "version.txt", 64 * 1024), Charsets.UTF_8))
            ?: throw IllegalStateException("bad version file")
        if (!(remote > mine)) {
            pendingRemote = 0
            say(ctx, "up to date ($mine)")
            return
        }
        pendingRemote = remote
        if (remote == offeredRemote) {
            say(ctx, "update $remote already offered")
            return
        }
        offeredRemote = remote
        say(ctx, "update $remote available")
        ctx.runOnUiThread { askApproval(ctx, remote) }
    }

    private fun askApproval(ctx: Activity, remote: Int) {
        if (ctx.isFinishing || ctx.isDestroyed) return
        AlertDialog.Builder(ctx)
            .setTitle("Update available")
            .setMessage("Build $remote is available. Download and install now?")
            .setPositiveButton("Download & install") { _, _ -> confirm(ctx, approved = true) }
            .setNegativeButton("Cancel") { _, _ -> confirm(ctx, approved = false) }
            .show()
    }

    fun confirm(ctx: Activity, approved: Boolean) {
        if (!approved) {
            pendingRemote = 0
            say(ctx, "update canceled")
            return
        }
        if (!UpdatePolicy.canInstall(UpdateTrigger.CONFIRMATION, approved, pendingRemote, local(ctx))) {
            say(ctx, "no approved update pending")
            return
        }
        if (!busy.compareAndSet(false, true)) { say(ctx, "update already running"); return }
        Thread {
            try { downloadAndInstall(ctx) } catch (e: Exception) { say(ctx, "update failed: " + e.message) }
            finally { busy.set(false) }
        }.start()
    }

    private fun downloadAndInstall(ctx: Activity) {
        val mine = local(ctx)
        val remote = pendingRemote
        if (!UpdatePolicy.canInstall(UpdateTrigger.CONFIRMATION, true, remote, mine)) return
        say(ctx, "downloading build $remote…")
        val bytes = fetch(REL + "life360-monitor.apk", APK_CAP)
        if (bytes.size < 1024 * 1024) throw IllegalStateException("suspicious size ${bytes.size}")
        val want = String(fetch(REL + "life360-monitor.apk.sha256", 1024), Charsets.UTF_8)
            .trim().split(Regex("\\s+")).first().lowercase()
        val got = java.security.MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }
        if (want != got) throw IllegalStateException("hash mismatch")
        install(ctx, bytes)
        pendingRemote = 0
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
