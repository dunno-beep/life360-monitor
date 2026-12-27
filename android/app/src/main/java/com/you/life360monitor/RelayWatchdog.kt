package com.you.life360monitor

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock

object RelayWatchdog {
    private const val ACTION = "com.you.life360monitor.RELAY_WATCHDOG"
    private const val REQUEST = 8081
    const val INTERVAL_MS = 120_000L

    fun schedule(ctx: Context) {
        try {
            val app = ctx.applicationContext
            val am = app.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val i = Intent(app, RelayWatchdogReceiver::class.java).setAction(ACTION)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0)
            val pi = PendingIntent.getBroadcast(app, REQUEST, i, flags)
            am.setInexactRepeating(AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + INTERVAL_MS, INTERVAL_MS, pi)
        } catch (_: Exception) {}
    }

    fun ensure(ctx: Context) {
        try {
            if (!RelayService.ready()) RelayService.start(ctx.applicationContext)
        } catch (_: Exception) {}
    }
}

class RelayWatchdogReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent?) {
        RelayWatchdog.ensure(ctx)
        RelayWatchdog.schedule(ctx)
    }
}
