package com.you.life360monitor

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import java.security.MessageDigest

object Discovery {
    private var nsd: NsdManager? = null
    private var listener: NsdManager.RegistrationListener? = null
    private var retried = false
    private var retryRunnable: Runnable? = null

    fun start(ctx: Context) {
        retried = false
        startInternal(ctx)
    }

    private fun startInternal(ctx: Context) {
        if (listener != null) return
        val app = ctx.applicationContext
        try {
            val h = MessageDigest.getInstance("SHA-256").digest(BuildConfig.TOKEN.toByteArray())
                .take(4).joinToString("") { "%02x".format(it) }
            val info = NsdServiceInfo().apply {
                serviceName = "synci-$h"
                serviceType = "_sync._tcp"
                port = 8080
            }
            val l = object : NsdManager.RegistrationListener {
                override fun onServiceRegistered(i: NsdServiceInfo?) {}
                override fun onRegistrationFailed(i: NsdServiceInfo?, code: Int) {
                    if (listener == null || listener === l) { listener = null; nsd = null }
                    if (!retried) {
                        retried = true
                        val r = Runnable { retryRunnable = null; startInternal(app) }
                        retryRunnable = r
                        Handler(Looper.getMainLooper()).postDelayed(r, 5_000)
                    }
                }
                override fun onServiceUnregistered(i: NsdServiceInfo?) {}
                override fun onUnregistrationFailed(i: NsdServiceInfo?, code: Int) {}
            }
            val m = ctx.getSystemService(Context.NSD_SERVICE) as NsdManager
            nsd = m
            listener = l
            m.registerService(info, NsdManager.PROTOCOL_DNS_SD, l)
        } catch (e: Exception) {}
    }

    fun stop() {
        retryRunnable?.let { Handler(Looper.getMainLooper()).removeCallbacks(it) }
        retryRunnable = null
        try { listener?.let { nsd?.unregisterService(it) } } catch (e: Exception) {}
        listener = null
        nsd = null
    }
}
