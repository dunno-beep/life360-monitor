package com.you.life360monitor

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, i: Intent?) {
        if (i?.action != Intent.ACTION_BOOT_COMPLETED) return
        try { RelayService.start(ctx) } catch (e: Exception) { }
    }
}
