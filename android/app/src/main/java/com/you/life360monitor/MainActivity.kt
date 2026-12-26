package com.you.life360monitor

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONObject
import java.io.File
import java.net.URL

class MainActivity : Activity() {

  private var web: WebView? = null
  private var routeMonitor: AudioRouteMonitor? = null
  private val rel = "https://github.com/dunno-beep/life360-monitor/releases/download/latest/"

  inner class Bridge {
    @JavascriptInterface fun send(s: String) { RelayService.instance?.send(s) }
    @JavascriptInterface fun token(): String = BuildConfig.TOKEN
    @JavascriptInterface fun relay(): String = RelaySupervisor.status()
    @JavascriptInterface fun relayRepo(): String =
        getSharedPreferences("l360", 0).getString("repo", "") ?: ""
    @JavascriptInterface fun setRepo(p: String) { RelaySupervisor.setRepo(this@MainActivity, p) }
    @JavascriptInterface fun openTailscale() {
        try { startActivity(packageManager.getLaunchIntentForPackage("com.tailscale.ipn")) } catch (e: Exception) {}
    }
    @JavascriptInterface fun openTermux() {
        try { startActivity(packageManager.getLaunchIntentForPackage("com.termux")) } catch (e: Exception) {}
    }
    @JavascriptInterface fun openUrl(url: String) {
        try {
            val u = Uri.parse(url)
            if (u.scheme != "http" && u.scheme != "https") return
            startActivity(Intent(Intent.ACTION_VIEW, u).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (e: Exception) {}
    }
    @JavascriptInterface fun save(name: String, text: String): Boolean =
      try { write(name, text.toByteArray(Charsets.UTF_8), "application/json", "exports") != null } catch (e: Exception) { false }
    @JavascriptInterface fun saveB64(name: String, b64: String): Boolean = writeB64(name, b64, "image/jpeg", "pics")
    @JavascriptInterface fun saveClip(name: String, b64: String): Boolean {
      val safe = SavePolicy.safeName(name, "clip.wav").let { if (it.endsWith(".wav")) it else "$it.wav" }
      return writeB64(safe, b64, "audio/wav", "clips")
    }
    @JavascriptInterface fun playClip(name: String, b64: String): Boolean =
      ClipPlayer.play(this@MainActivity, name, b64)
    @JavascriptInterface fun notify(title: String, body: String) { post(title, body) }
    @JavascriptInterface fun version(): String = BuildConfig.VERSION_CODE.toString()
    @JavascriptInterface fun checkUpdate() { Updater.check(this@MainActivity, true) }
    @JavascriptInterface fun openDownloads() {
      for (u in listOf(
        "content://com.android.externalstorage.documents/document/primary%3ADownload%2Flife360",
        "content://com.android.externalstorage.documents/root/primary")) {
        try {
          startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(Uri.parse(u), "resource/folder"))
          return
        } catch (e: Exception) { }
      }
    }
  }

  private fun buildStamp(): String {
    return try { assets.open("version.txt").bufferedReader().readText().trim() } catch (e: Exception) { "dev" }
  }

  private fun doUpdateLegacy() {
    var msg: String
    try {
      val mine = buildStamp()
      val remote = URL(rel + "version.txt").openStream().bufferedReader().readText().trim()
      val mineN = mine.toIntOrNull()
      val remoteN = remote.toIntOrNull()
      if (mineN != null && remoteN != null && remoteN == mineN) {
        msg = "up to date " + mine.take(7)
      } else {
        val bytes = URL(rel + "life360-monitor.apk").openStream().use { it.readBytes() }
        val uri = write("life360-monitor.apk", bytes, "application/vnd.android.package-archive")
        msg = "got " + (bytes.size / 1024) + "k - tap install"
        if (uri != null) {
          val i = Intent(Intent.ACTION_VIEW)
          i.setDataAndType(uri, "application/vnd.android.package-archive")
          i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
          i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
          startActivity(i)
        }
      }
    } catch (e: Exception) { msg = "update failed: " + e.message }
    val m = msg
    web?.post { web?.evaluateJavascript("window.__upd(" + JSONObject.quote(m) + ")", null) }
  }

  private fun write(name: String, bytes: ByteArray, mime: String, sub: String = "pics"): Uri? = Saver.save(this, name, bytes, mime, sub)

  private fun writeB64(name: String, b64: String, mime: String, sub: String): Boolean =
    try { write(name, Base64.decode(b64, Base64.DEFAULT), mime, sub) != null } catch (e: Exception) { false }

  private fun writeOld(name: String, bytes: ByteArray, mime: String): Uri? {
    try {
      if (Build.VERSION.SDK_INT >= 29) {
        val cv = ContentValues()
        cv.put(MediaStore.MediaColumns.DISPLAY_NAME, name)
        cv.put(MediaStore.MediaColumns.MIME_TYPE, mime)
        cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv)
        if (uri != null) contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
        return uri
      } else {
        val f = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), name)
        f.writeBytes(bytes)
        return Uri.fromFile(f)
      }
    } catch (e: Exception) { return null }
  }

  private var lastNote = ""

  private fun post(title: String, body: String) {
    val key = title + "|" + body
    if (key == lastNote) return
    lastNote = key
    try {
      val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
      if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(NotificationChannel("l360", "Life360", NotificationManager.IMPORTANCE_MIN))
      val n = Notification.Builder(this, "l360")
        .setContentTitle(title)
        .setContentText(body)
        .setSmallIcon(android.R.drawable.ic_menu_mylocation)
        .setAutoCancel(true)
        .build()
      nm.notify((System.currentTimeMillis() % 1000).toInt(), n)
    } catch (e: Exception) { }
  }

  @SuppressLint("SetJavaScriptEnabled")
  override fun onCreate(state: Bundle?) {
    super.onCreate(state)
    RelayService.start(this)
    val w = WebView(this)
    w.settings.javaScriptEnabled = true
    w.settings.domStorageEnabled = true
    w.settings.mediaPlaybackRequiresUserGesture = false
    w.webViewClient = object : WebViewClient() {
      override fun onPageFinished(view: WebView?, url: String?) {
        super.onPageFinished(view, url)
        RelayService.onWebViewReady()
      }
    }
    w.webChromeClient = object : android.webkit.WebChromeClient() {
      override fun onConsoleMessage(m: android.webkit.ConsoleMessage): Boolean {
        val msg = m.message()
        if (msg.startsWith("audio ")) android.util.Log.i("AudioState", msg)
        w.post { w.evaluateJavascript("window.__upd && window.__upd(" + org.json.JSONObject.quote("console: " + msg) + ")", null) }
        return true
      }
    }
    android.webkit.WebView.setWebContentsDebuggingEnabled(true)
    w.addJavascriptInterface(Bridge(), "Android")
    w.settings.cacheMode = android.webkit.WebSettings.LOAD_NO_CACHE
    w.loadUrl("file:///android_asset/index.html?v=" + BuildConfig.VERSION_CODE)
    web = w
    setContentView(w)
    routeMonitor = AudioRouteMonitor(this).also { it.start() }
    RelayService.onWebViewAttached(w)
    h.post(drain)
    if (getSharedPreferences("l360", 0).getBoolean("autoUpdate", true)) {
      h.postDelayed({ Updater.check(this, false) }, 8000)
    }
    val perms = mutableListOf<String>()
    if (Build.VERSION.SDK_INT >= 33) perms += android.Manifest.permission.POST_NOTIFICATIONS
    perms += "com.termux.permission.RUN_COMMAND"
    if (Build.VERSION.SDK_INT < 29) perms += android.Manifest.permission.WRITE_EXTERNAL_STORAGE
    if (perms.isNotEmpty()) requestPermissions(perms.toTypedArray(), 1)
    try {
      val pm = getSystemService(android.os.PowerManager::class.java)
      val prefs = getSharedPreferences("l360", 0)
      if (pm != null && !pm.isIgnoringBatteryOptimizations(packageName) && !prefs.getBoolean("askedBatt", false)) {
        prefs.edit().putBoolean("askedBatt", true).apply()
        startActivity(Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).setData(android.net.Uri.parse("package:" + packageName)))
      }
    } catch (e: Exception) {}
  }

  override fun onStop() {
    super.onStop()
    RelayService.onActivityStopped()
  }

  override fun onBackPressed() {
    val w = web
    if (w != null && w.canGoBack()) w.goBack() else super.onBackPressed()
  }

  override fun onDestroy() {
    // Relay deliberately outlives the Activity.
    h.removeCallbacks(drain)
    routeMonitor?.stop(); routeMonitor = null
    ClipPlayer.stop()
    if (RelayService.webView === web) RelayService.webView = null
    RelayService.onWebViewDetached(web)
    RelayService.onActivityDestroyed()
    web = null
    super.onDestroy()
  }

  private val h = android.os.Handler(android.os.Looper.getMainLooper())

  private val drain = object : Runnable {
    override fun run() {
      val w = web
      if (w != null) {
        try {
          w.evaluateJavascript("(window.__out&&window.__out.length)?window.__out.shift():''") { r ->
            val s = try { (org.json.JSONTokener(r).nextValue() as? String) } catch (e: Exception) { null }
            if (!s.isNullOrBlank()) dispatch(s)
          }
        } catch (e: Exception) { }
      }
      h.postDelayed(this, 250)
    }
  }

  private fun dispatch(s: String) {
    try {
      val o = JSONObject(s)
      when (o.optString("__native")) {
        "save" -> write(o.getString("name"), o.getString("text").toByteArray(Charsets.UTF_8), "application/json", "exports")
        "saveB64" -> writeB64(o.getString("name"), o.getString("b64"), "image/jpeg", "pics")
        "saveClip" -> {
          val safe = SavePolicy.safeName(o.getString("name"), "clip.wav").let { if (it.endsWith(".wav")) it else "$it.wav" }
          writeB64(safe, o.getString("b64"), "audio/wav", "clips")
        }
        "notify" -> post(o.optString("title"), o.optString("body"))
        "update" -> Updater.check(this, true)
        else -> RelayService.instance?.send(s)
      }
    } catch (e: Exception) { }
  }
}
