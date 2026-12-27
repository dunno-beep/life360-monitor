package com.you.life360monitor

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent?) {
        val a = intent?.action ?: return
        if (a != Intent.ACTION_BOOT_COMPLETED &&
            a != Intent.ACTION_MY_PACKAGE_REPLACED) return
        try { RelayService.start(ctx.applicationContext) } catch (e: Exception) { }
        RelayWatchdog.schedule(ctx.applicationContext)
    }
}
