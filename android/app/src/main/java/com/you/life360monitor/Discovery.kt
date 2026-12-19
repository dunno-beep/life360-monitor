package com.you.life360monitor

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import java.security.MessageDigest

object Discovery {
    private var nsd: NsdManager? = null
    private var listener: NsdManager.RegistrationListener? = null

    fun start(ctx: Context) {
        if (listener != null) return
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
                override fun onRegistrationFailed(i: NsdServiceInfo?, code: Int) {}
                override fun onServiceUnregistered(i: NsdServiceInfo?) {}
                override fun onUnregistrationFailed(i: NsdServiceInfo?, code: Int) {}
            }
            val m = ctx.getSystemService(Context.NSD_SERVICE) as NsdManager
            m.registerService(info, NsdManager.PROTOCOL_DNS_SD, l)
            nsd = m
            listener = l
        } catch (e: Exception) {}
    }

    fun stop() {
        try { listener?.let { nsd?.unregisterService(it) } } catch (e: Exception) {}
        listener = null
        nsd = null
    }
}
