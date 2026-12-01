package com.you.life360monitor

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import java.net.HttpURLConnection
import java.net.NetworkInterface
import java.net.URL

object RelaySupervisor {
    private const val TAG = "RelaySup"
    private const val PORT = 8080
    private const val TERMUX_PKG = "com.termux"
    private const val TS_PKG = "com.tailscale.ipn"
    private const val PREFS = "l360"
    private const val DEFAULT_DIR = "/data/data/com.termux/files/home/life360-monitor"

    enum class State { OFF, WAIT_TAILNET, WAIT_TERMUX, STARTING, UP, DOWN, FATAL }

    @Volatile private var state = State.OFF
    @Volatile private var lastNote = ""
    @Volatile private var running = false
    @Volatile private var fails = 0
    @Volatile private var attempts = 0
    @Volatile private var nextAt = 0L

    private var thread: HandlerThread? = null
    private var h: Handler? = null
    private var app: Context? = null

    private val POLL_MS = 15_000L

    fun start(ctx: Context) {
        if (running) return
        app = ctx.applicationContext
        running = true
        fails = 0; attempts = 0; nextAt = 0L
        val t = HandlerThread("relay-sup").also { it.start() }
        thread = t
        h = Handler(t.looper)
        h?.postDelayed({ run() }, 0)
    }

    fun stop() {
        running = false
        state = State.OFF
        thread?.quitSafely()
        thread = null; h = null; app = null
    }

    fun status(): String = "${state.name}|${lastNote}"

    private fun set(s: State, note: String = "") {
        if (s == state && note == lastNote) return
        state = s; lastNote = note
        if (s != State.OFF) Log.i(TAG, "$s $note")
        RelayService.pushRelay(status())
    }

    private fun schedule(delayMs: Long) { h?.postDelayed({ run() }, delayMs) }

    private fun run() {
        val ctx = app ?: return
        if (!running) return

        when {
            !installed(ctx, TERMUX_PKG) -> { set(State.FATAL, "Termux not installed"); schedule(60_000); return }
            !installed(ctx, TS_PKG)     -> { set(State.FATAL, "Tailscale not installed"); schedule(60_000); return }
            !tailnetUp()                -> { set(State.WAIT_TAILNET, "waiting for tailnet"); schedule(5_000); return }
            healthy()                   -> { fails = 0; set(State.UP, ""); schedule(POLL_MS); return }
            state == State.OFF          -> { set(State.STARTING, "starting"); fire(ctx); schedule(6_000); return }
        }

        fails++
        set(State.DOWN, "no response ($fails)")
        if (fails < 2) { schedule(4_000); return }

        val now = System.currentTimeMillis()
        if (now < nextAt) { schedule(nextAt - now); return }
        if (attempts >= 20) { attempts = 0; set(State.FATAL, "cooling down"); schedule(300_000); return }
        attempts++
        val backoff = minOf(15_000L * attempts, 300_000L)
        nextAt = now + backoff
        set(State.STARTING, "restart #$attempts")
        fire(ctx)
        schedule(6_000)
    }

    private fun installed(ctx: Context, pkg: String) = try {
        ctx.packageManager.getPackageInfo(pkg, 0); true
    } catch (e: PackageManager.NameNotFoundException) { false }

    private fun tailnetUp(): Boolean = try {
        NetworkInterface.getNetworkInterfaces().toList().any { nif ->
            nif.isUp && nif.inetAddresses.toList().any { a ->
                val b = a.address
                b.size == 4 && (b[0].toInt() and 0xFF) == 100 && (b[1].toInt() and 0xC0) == 0x40
            }
        }
    } catch (e: Exception) { false }

    private fun healthy(): Boolean = try {
        val c = URL("http://127.0.0.1:$PORT/health").openConnection() as HttpURLConnection
        c.connectTimeout = 1500; c.readTimeout = 1500
        val ok = c.responseCode == 200
        c.disconnect()
        ok
    } catch (e: Exception) { false }

    private fun fire(ctx: Context) {
        val dir = ctx.getSharedPreferences(PREFS, 0).getString("repo", null) ?: DEFAULT_DIR
        val i = Intent("com.termux.RUN_COMMAND").apply {
            setClassName(TERMUX_PKG, "com.termux.app.RunCommandService")
            putExtra("com.termux.RUN_COMMAND_PATH", "/data/data/com.termux/files/usr/bin/bash")
            putExtra("com.termux.RUN_COMMAND_ARGUMENTS",
                arrayOf("-lc", "cd ${shellQuote(dir)} && exec bash start-relay.sh"))
            putExtra("com.termux.RUN_COMMAND_WORKDIR", dir)
            putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
            putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "1")
        }
        try { ctx.startForegroundService(i) }
        catch (e: Exception) {
            try { ctx.startService(i) }
            catch (e2: Exception) { set(State.FATAL, "cannot reach Termux: ${e2.message}") }
        }
    }

    private fun shellQuote(s: String) = "'" + s.replace("'", "'\\''") + "'"

    fun setRepo(ctx: Context, dir: String) {
        ctx.getSharedPreferences(PREFS, 0).edit().putString("repo", dir.trim()).apply()
    }
}
