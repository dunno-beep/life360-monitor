package com.you.life360monitor

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Base64
import android.webkit.WebView
import org.eclipse.paho.client.mqttv3.MqttAsyncClient
import org.eclipse.paho.client.mqttv3.MqttCallbackExtended
import org.eclipse.paho.client.mqttv3.MqttConnectOptions
import org.eclipse.paho.client.mqttv3.MqttMessage
import org.eclipse.paho.client.mqttv3.IMqttDeliveryToken
import org.eclipse.paho.client.mqttv3.IMqttActionListener
import org.eclipse.paho.client.mqttv3.IMqttToken
import org.eclipse.paho.client.mqttv3.persist.MemoryPersistence
import org.json.JSONObject
import java.util.UUID

class RelayService : Service() {

    private var wake: PowerManager.WakeLock? = null
    internal val lifecycle = RelayLifecycle()
    @Volatile private var client: MqttAsyncClient? = null
    @Volatile private var srv: RelayServer? = null
    private var portTries = 0
    @Volatile private var mqttTries = 0
    private val h = android.os.Handler(android.os.Looper.getMainLooper())
    private val sweeper = object : Runnable {
        override fun run() {
            try { srv?.sweep() } catch (e: Exception) { }
            h.postDelayed(this, 3_600_000)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        lifecycle.onServiceCreated()
        val prefs = getSharedPreferences("l360relay", 0)
        val tag = java.security.MessageDigest.getInstance("SHA-256")
            .digest(BuildConfig.TOKEN.toByteArray()).take(8).joinToString("") { "%02x".format(it) }
        if (prefs.getString("toktag", "") != tag) prefs.edit().clear().putString("toktag", tag).commit()
        RelayCrypto.loadSeen(prefs)
        Crypto.loadSeen(prefs)

        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wake = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "life360monitor:relay")
        wake?.acquire()

        val chan = "monitor"
        val nm = getSystemService(NotificationManager::class.java)
        if (nm.getNotificationChannel(chan) == null) {
            nm.createNotificationChannel(
                NotificationChannel(chan, "Life360", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val notif = Notification.Builder(this, chan)
            .setContentTitle("synci")
            .setContentText("Background sync")
            .setSmallIcon(android.R.drawable.presence_online)
            .setOngoing(true)
            .build()
        val fgMask = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE or ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(1, notif, fgMask)
        } else {
            startForeground(1, notif)
        }
        RelayService.foregroundServiceType = fgMask
        android.util.Log.i("RelayService", "foregroundServiceType mask=0x" + Integer.toHexString(fgMask))

        startServer()
        Discovery.start(this)
        RetentionScheduler.schedule(this)
        if (srv?.externalBrokerEnabled() == true) connect()
        h.postDelayed(sweeper, 60_000)
        RelaySupervisor.start(this)
    }

    private fun connect() {
        if (instance !== this) return
        val old = client
        client = null
        try { old?.close() } catch (e: Exception) { }
        try {
            val cid = "l360and" + UUID.randomUUID().toString().take(8)
            val c = MqttAsyncClient("ssl://broker.emqx.io:8883", cid, MemoryPersistence())
            c.setCallback(object : MqttCallbackExtended {
                override fun connectComplete(reconnect: Boolean, serverURI: String?) {
                    if (client !== c || instance !== this@RelayService) return
                    mqttTries = 0
                    try {
                        val base = Crypto.topic()
                        c.subscribe(arrayOf("$base/up", "$base/bin"), intArrayOf(1, 0))
                    } catch (e: Exception) {
                        if (client === c && instance === this@RelayService) {
                            try { c.close() } catch (x: Exception) { }
                            scheduleReconnect()
                        }
                    }
                }
                override fun connectionLost(cause: Throwable?) {}
                override fun deliveryComplete(token: IMqttDeliveryToken?) {}
                override fun messageArrived(topic: String?, msg: MqttMessage?) {
                    val p = msg?.payload ?: return
                    if (topic != null && topic.endsWith("/bin")) {
                        Crypto.openBinary(p)?.let {
                            pushBin(it)
                            srv?.broadcastBinary(it)
                        }
                        return
                    }
                    val plain = Crypto.open(String(p)) ?: return
                    val o = try { JSONObject(plain) } catch (e: Exception) { null }
                    val id = o?.optString("id") ?: ""
                    val nativeCmd = o?.optString("type") == "cmd" &&
                        (o.optString("cmd") == "relayUp" || o.optString("cmd") == "relayDown")
                    if (nativeCmd) {
                        val s = srv
                        if (id.isNotEmpty() && s != null) {
                            if (!s.firstSeen(id)) {
                                send(JSONObject().put("type", "ack").put("id", id).toString())
                                return
                            }
                            s.saveSeenIds()
                        }
                        if (handleNative(plain)) {
                            if (id.isNotEmpty()) {
                                send(JSONObject().put("type", "ack").put("id", id).toString())
                            }
                            return
                        }
                    }
                    val server = srv
                    if (server != null) {
                        server.ingestDevice(plain)
                    }
                }
            })
            client = c
            val o = MqttConnectOptions()
            o.isAutomaticReconnect = true
            o.isCleanSession = true
            o.keepAliveInterval = 30
            o.connectionTimeout = 15
            c.connect(o, null, object : IMqttActionListener {
                override fun onSuccess(asyncActionToken: IMqttToken?) {
                    if (client === c && instance === this@RelayService) mqttTries = 0
                }
                override fun onFailure(asyncActionToken: IMqttToken?, exception: Throwable?) {
                    if (client === c && instance === this@RelayService) scheduleReconnect()
                }
            })
        } catch (e: Exception) {
            if (instance === this) scheduleReconnect()
        }
    }

    private fun scheduleReconnect() {
        if (instance !== this) return
        val attempt = mqttTries++
        val delay = RetryPolicy().delayMs(attempt)
        h.postDelayed({ if (instance === this) connect() }, delay)
    }

    private fun publishDown(plain: String): Boolean {
        val c = client ?: return false
        val sealed = Crypto.seal(plain, 3) ?: return false
        return try {
            c.publish(
                Crypto.topic() + "/down",
                MqttMessage(sealed.toByteArray()).apply { qos = 1 }
            )
            true
        } catch (e: Exception) { false }
    }

    private fun applyBrokerMode() {
        h.post {
            if (instance === this) {
                val want = srv?.externalBrokerEnabled() == true
                val has = client != null
                if (want && !has) {
                    connect()
                } else if (!want && has) {
                    val old = client
                    client = null
                    try { old?.close() } catch (e: Exception) {}
                }
            }
        }
    }

    fun send(plain: String) {
        val server = srv
        if (server != null) {
            server.handleControl(plain)
            return
        }
        publishDown(plain)
    }

    private fun handleNative(json: String): Boolean = try {
        val o = JSONObject(json)
        if (o.optString("type") == "cmd") when (o.optString("cmd")) {
            "relayUp" -> { RelaySupervisor.start(this); true }
            "relayDown" -> { RelaySupervisor.stop(); true }
            else -> false
        } else false
    } catch (e: Exception) { false }

    private fun pushText(json: String) {
        val w = webView ?: return
        w.post { w.evaluateJavascript("ws.onmessage({data:" + JSONObject.quote(json) + "})", null) }
    }

    private fun pushBin(d: ByteArray) {
        val w = webView ?: return
        if (d.isEmpty()) return
        if (d[0] == 0x01.toByte()) {
            val b64 = Base64.encodeToString(d.copyOfRange(1, d.size), Base64.NO_WRAP)
            w.post { w.evaluateJavascript("__frame('" + b64 + "')", null) }
            return
        }
        val b64 = Base64.encodeToString(d, Base64.NO_WRAP)
        w.post { w.evaluateJavascript("__bin('" + b64 + "')", null) }
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Swiping the task must not take the relay with it: re-post the
        // foreground notification and let START_STICKY re-enter onStartCommand.
        try {
            val i = Intent(this, RelayService::class.java)
            val pi = android.app.PendingIntent.getService(
                this, 0, i, android.app.PendingIntent.FLAG_IMMUTABLE)
            val notif = Notification.Builder(this, "monitor")
                .setContentTitle("synci")
                .setContentText("Background sync")
                .setSmallIcon(android.R.drawable.presence_online)
                .setOngoing(true)
                .setContentIntent(pi)
                .build()
            val nm = getSystemService(NotificationManager::class.java)
            nm.notify(1, notif)
        } catch (e: Exception) { }
        super.onTaskRemoved(rootIntent)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (wake?.isHeld != true) wake?.acquire()
        if (!lifecycle.serviceActiveNow()) lifecycle.onServiceCreated()
        startServer()
        return START_STICKY
    }

    fun isReady(): Boolean = lifecycle.ready() && srv?.isAlive == true

    private fun startServer() {
        if (srv?.isAlive == true) { lifecycle.onServerStarted(); return }
        try { srv?.shutdown() } catch (e: Exception) { }
        srv = null
        try {
            srv = RelayServer(this).also {
                it.downFallback = { p -> if (it.publishEmbeddedDown(p)) true else publishDown(p) }
                it.onSettingsChanged = { applyBrokerMode() }
                it.start(30000, false)
            }
            lifecycle.onServerStarted()
            if (portTries > 0) { pushRelay("UP|recovered after $portTries"); portTries = 0 }
        } catch (e: Exception) {
            srv = null
            lifecycle.onServerStopped()
            portTries++
            pushRelay("DOWN|bind failed $portTries: " + e.message)
            if (portTries <= 12) h.postDelayed({ startServer() }, RetryPolicy().delayMs(portTries - 1))
            else pushRelay("FATAL|port 8080 unavailable")
        }
    }

    override fun onDestroy() {
        instance = null
        lifecycle.onServerStopped()
        lifecycle.onServiceDestroyed()
        h.removeCallbacksAndMessages(null)
        try { srv?.shutdown() } catch (e: Exception) { }
        srv = null
        Discovery.stop()
        RelaySupervisor.stop()
        val c = client
        client = null
        try { c?.disconnect() } catch (e: Exception) { }
        try { c?.close() } catch (e: Exception) { }
        try { if (wake?.isHeld == true) wake?.release() } catch (e: Exception) { }
        super.onDestroy()
    }

    companion object {
        @Volatile var foregroundServiceType: Int = 0
        @Volatile var instance: RelayService? = null
        @Volatile var webView: WebView? = null

        @JvmStatic fun ready(): Boolean = instance?.isReady() == true

        @JvmStatic fun onWebViewReady() {
            instance?.srv?.pushSnapshot()
        }

        @JvmStatic fun onWebViewAttached(w: WebView) {
            webView = w
            instance?.lifecycle?.onWebViewAttached()
            instance?.srv?.noteWebViewAttached()
        }

        @JvmStatic fun onWebViewDetached(w: WebView?) {
            if (w == null || webView === w) webView = null
            instance?.lifecycle?.onWebViewDetached()
        }

        @JvmStatic fun onActivityStopped() { instance?.lifecycle?.onActivityStopped() }
        @JvmStatic fun onActivityDestroyed() { instance?.lifecycle?.onActivityDestroyed() }

        fun pushRelay(status: String) {
            val p = status.substringBefore('|')
            instance?.send("{\"type\":\"relayStatus\",\"state\":\"$p\"}")
            val w = webView ?: return
            w.post { w.evaluateJavascript("window.__relay && window.__relay(" + JSONObject.quote(status) + ")", null) }
        }

        fun start(ctx: Context) {
            val i = Intent(ctx, RelayService::class.java)
            if (Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i) else ctx.startService(i)
        }
    }
}
