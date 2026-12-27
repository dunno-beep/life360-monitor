package com.you.life360monitor

import android.app.Application

class MonitorApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        try { RelayService.start(this) } catch (_: Exception) {}
        RelayWatchdog.schedule(this)
    }
}
