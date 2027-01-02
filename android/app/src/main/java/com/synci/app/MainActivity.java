package com.synci.app;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import org.json.JSONObject;
import org.json.JSONTokener;

public class MainActivity extends Activity {
    private WebView web;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private int retries = 0;
    private String lastNote = "";
    private long lastPcmForwardMs = 0;
    private final Runnable uiListener = new Runnable() {
        @Override public void run() {
            pushStateToWeb();
            pushUiEventsToWeb();
        }
    };
    private boolean destroyed = false;

    private final Runnable hourlyUpdate = new Runnable() {
        @Override public void run() {
            if (destroyed) return;
            checkUpdateSilently();
            if (!destroyed) handler.postDelayed(this, 3600000L);
        }
    };

    private void checkUpdateSilently() {
        Updater.check(this, false);
    }

    private final Runnable drain = new Runnable() {
        @Override public void run() {
            WebView w = web;
            if (w != null) {
                try {
                    w.evaluateJavascript("(window.__out&&window.__out.length)?window.__out.shift():''", value -> {
                        String s = null;
                        try {
                            Object v = new JSONTokener(value).nextValue();
                            if (v instanceof String) s = (String) v;
                        } catch (Exception ignored) {}
                        if (s != null && !s.trim().isEmpty()) dispatch(s);
                    });
                } catch (Exception ignored) {}
            }
            if (!destroyed) handler.postDelayed(this, 250);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        try { RelayService.start(this); } catch (Exception ignored) {}
        handler.postDelayed(hourlyUpdate, 8000L);
        RelayWatchdog.schedule(this);
        checkOldPackageOnce();
        requestBatteryExemption();
        web = new WebView(this);
        web.addJavascriptInterface(new Bridge(), "Android");
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setCacheMode(WebSettings.LOAD_NO_CACHE);
        web.setWebViewClient(new WebViewClient() {
            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (!request.isForMainFrame()) return;
                retryLoad();
            }
            @Override
            public void onPageFinished(WebView view, String url) {
                if (url != null && url.contains("index.html")) retries = 0;
                pushStateToWeb();
            }
        });
        RelayService.setUiListener(uiListener);
        setContentView(web);
        handler.postDelayed(this::loadRelay, 250);
        handler.post(drain);
        requestMissingPermissions();
    }

    private void requestMissingPermissions() {
        try {
            java.util.ArrayList<String> perms = new java.util.ArrayList<>();
            if (Build.VERSION.SDK_INT >= 33) perms.add(Manifest.permission.POST_NOTIFICATIONS);
            perms.add("com.termux.permission.RUN_COMMAND");
            if (Build.VERSION.SDK_INT < 29) perms.add(Manifest.permission.WRITE_EXTERNAL_STORAGE);
            if (!perms.isEmpty()) requestPermissions(perms.toArray(new String[0]), 1);
        } catch (Exception ignored) {}
    }

    private void checkOldPackageOnce() {
        try {
            SharedPreferences prefs = getSharedPreferences("sync2", MODE_PRIVATE);
            if (prefs.getBoolean("old_pkg_checked", false)) return;
            prefs.edit().putBoolean("old_pkg_checked", true).apply();
            boolean oldPresent;
            try {
                getPackageManager().getPackageInfo("com.you.life360monitor", 0);
                oldPresent = true;
            } catch (PackageManager.NameNotFoundException e) {
                oldPresent = false;
            }
            if (oldPresent) {
                new AlertDialog.Builder(this)
                        .setTitle("Old app still installed")
                        .setMessage("Uninstall com.you.life360monitor before installing com.synci.app, then re-pair and redo the battery exemption.")
                        .setPositiveButton("OK", null)
                        .show();
            }
        } catch (Exception ignored) {}
    }

    private void requestBatteryExemption() {
        try {
            SharedPreferences prefs = getSharedPreferences("sync2", MODE_PRIVATE);
            if (prefs.getBoolean("battery_prompt_shown", false)) return;
            prefs.edit().putBoolean("battery_prompt_shown", true).apply();
            openBatteryExemptionSettings();
        } catch (Exception ignored) {}
    }

    private void openBatteryExemptionSettings() {
        try {
            PowerManager pm = getSystemService(PowerManager.class);
            if (pm != null && !pm.isIgnoringBatteryOptimizations(getPackageName())) {
                Intent i = new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:" + getPackageName()));
                startActivity(i);
            }
        } catch (Exception ignored) {}
    }

    private boolean batteryExempt() {
        try {
            PowerManager pm = getSystemService(PowerManager.class);
            return pm != null && pm.isIgnoringBatteryOptimizations(getPackageName());
        } catch (Exception e) { return false; }
    }

    private void pushUiEventsToWeb() {
        if (destroyed) return;
        handler.post(new Runnable() {
            @Override public void run() {
                if (destroyed || web == null) return;
                String json;
                while ((json = RelayService.pollUiEvent()) != null) {
                    try {
                        JSONObject o = new JSONObject(json);
                        if ("pcm".equals(o.optString("type"))) {
                            long now = android.os.SystemClock.elapsedRealtime();
                            if (now - lastPcmForwardMs < 100) continue;
                            lastPcmForwardMs = now;
                        }
                    } catch (Exception ignored) {}
                    String js = "window.__msg && window.__msg(" + JSONObject.quote(json) + ")";
                    try { web.evaluateJavascript(js, null); } catch (Exception ignored) {}
                }
            }
        });
    }

    private void pushStateToWeb() {
        if (destroyed) return;
        final String state = RelayService.stateJson();
        handler.post(new Runnable() {
            @Override public void run() {
                if (destroyed || web == null) return;
                String js = "window.__relayPush && window.__relayPush(" + JSONObject.quote(state) + ")";
                try { web.evaluateJavascript(js, null); } catch (Exception ignored) {}
            }
        });
    }

    private String versionCode() {
        try {
            PackageInfo pi = getPackageManager().getPackageInfo(getPackageName(), 0);
            long code = Build.VERSION.SDK_INT >= 28 ? pi.getLongVersionCode() : pi.versionCode;
            return String.valueOf(code);
        } catch (Exception e) {
            return String.valueOf(BuildConfig.VERSION_CODE);
        }
    }

    private void loadRelay() {
        if (web != null && !destroyed) {
            web.loadUrl("file:///android_asset/index.html?v=" + versionCode());
        }
    }

    private void retryLoad() {
        if (retries >= 12) return;
        retries++;
        handler.postDelayed(this::loadRelay, 300);
    }

    private void dispatch(String s) {
        try {
            JSONObject o = new JSONObject(s);
            switch (o.optString("__native")) {
                case "save": {
                    byte[] bytes = o.optString("text", "").getBytes(java.nio.charset.StandardCharsets.UTF_8);
                    Saver.save (this, o.optString("name", "file.txt"), bytes, "application/json", "exports");
                    break;
                }
                case "saveB64": {
                    Saver.writeB64(this, o.optString("name", "file.jpg"), o.optString("b64", ""), "image/jpeg", "pics");
                    break;
                }
                case "saveClip": {
                    String safe = Saver.safeName(o.optString("name", "clip.wav"), "clip.wav");
                    if (!safe.endsWith(".wav")) safe = safe + ".wav";
                    Saver.writeB64(this, safe, o.optString("b64", ""), "audio/wav", "clips");
                    break;
                }
                case "notify":
                    post(o.optString("title", ""), o.optString("body", ""));
                    break;
                case "update":
                    openUpdate();
                    break;
                default:
                    RelayService.sendRaw(s);
                    break;
            }
        } catch (Exception ignored) {}
    }

    private void post(String title, String body) {
        String key = title + "|" + body;
        if (key.equals(lastNote)) return;
        lastNote = key;
        post(this, title, body);
    }

    static void post(Context ctx, String title, String body) {
        try {
            NotificationManager nm = ctx.getSystemService(NotificationManager.class);
            if (nm == null) return;
            if (nm.getNotificationChannel(Protocol.CHANNEL_ID) == null) {
                NotificationChannel ch = new NotificationChannel(Protocol.CHANNEL_ID, "synci", NotificationManager.IMPORTANCE_MIN);
                ch.setSound(null, null);
                ch.enableVibration(false);
                ch.setShowBadge(false);
                nm.createNotificationChannel(ch);
            }
            Notification n = new Notification.Builder(ctx, Protocol.CHANNEL_ID)
                    .setContentTitle(title)
                    .setContentText(body)
                    .setSmallIcon(android.R.drawable.presence_online)
                    .setAutoCancel(true)
                    .build();
            nm.notify ((int) (System.currentTimeMillis() % 1000), n);
        } catch (Exception ignored) {}
    }

    private void openUpdate() {
        Updater.check(this, true);
    }

    private void openExternal(String url) {
        try {
            Uri u = Uri.parse(url);
            if (!"http".equals(u.getScheme()) && !"https".equals(u.getScheme())) return;
            startActivity(new Intent(Intent.ACTION_VIEW, u).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        } catch (Exception ignored) {}
    }

    public class Bridge {
        @JavascriptInterface
        public String getState() { return RelayService.stateJson(); }
        @JavascriptInterface
        public void triggerPhoto() { RelayService.sendCommand("snap", 0); }
        @JavascriptInterface
        public void triggerClip() { RelayService.sendCommand("listen", 5); }
        @JavascriptInterface
        public void requestLocation() { RelayService.sendCommand("locate", 0); }
        @JavascriptInterface
        public void triggerListen(int seconds) { RelayService.sendCommand("listen", seconds > 0 ? seconds : 0); }
        @JavascriptInterface
        public void stopListen() { RelayService.sendCommand("stopListen", 0); }
        @JavascriptInterface
        public void triggerFront() { RelayService.sendCommand("front", 0); }
        @JavascriptInterface
        public boolean isBatteryExempt() { return batteryExempt(); }
        @JavascriptInterface
        public void requestBatteryExemption() { openBatteryExemptionSettings(); }

        @JavascriptInterface
        public String token() { return Protocol.DEVICE_TOKEN; }
        @JavascriptInterface
        public boolean send(String s) { return RelayService.sendRaw(s); }
        @JavascriptInterface
        public String relay() { return RelayService.stateJson(); }
        @JavascriptInterface
        public String relayRepo() {
            return getSharedPreferences("sync2", MODE_PRIVATE).getString("repo", "");
        }
        @JavascriptInterface
        public void setRepo(String p) {
            getSharedPreferences("sync2", MODE_PRIVATE).edit().putString("repo", p).apply();
        }
        @JavascriptInterface
        public boolean save(String name, String text) {
            try {
                return Saver.save (MainActivity.this, name,
                        text.getBytes(java.nio.charset.StandardCharsets.UTF_8),
                        "application/json", "exports") != null;
            } catch (Exception e) { return false; }
        }
        @JavascriptInterface
        public boolean saveB64(String name, String b64) {
            return Saver.writeB64(MainActivity.this, name, b64, "image/jpeg", "pics");
        }
        @JavascriptInterface
        public boolean saveClip(String name, String b64) {
            String safe = Saver.safeName(name, "clip.wav");
            if (!safe.endsWith(".wav")) safe = safe + ".wav";
            return Saver.writeB64(MainActivity.this, safe, b64, "audio/wav", "clips");
        }
        @JavascriptInterface
        public void notify(String title, String body) { post(title, body); }
        @JavascriptInterface
        public String version() { return versionCode(); }
        @JavascriptInterface
        public void checkUpdate() { openUpdate(); }
        @JavascriptInterface
        public void openDownloads() {
            String[] uris = {
                    "content://com.android.externalstorage.documents/document/primary%3ADownload%2Flife360",
                    "content://com.android.externalstorage.documents/root/primary"
            };
            for (String u : uris) {
                try {
                    startActivity(new Intent(Intent.ACTION_VIEW)
                            .setDataAndType(Uri.parse(u), "resource/folder"));
                    return;
                } catch (Exception ignored) {}
            }
        }
        @JavascriptInterface
        public void openUrl(String url) { openExternal(url); }
        @JavascriptInterface
        public void openTermux() {
            try {
                Intent i = getPackageManager().getLaunchIntentForPackage("com.termux");
                if (i != null) startActivity(i);
            } catch (Exception ignored) {}
        }
        @JavascriptInterface
        public void openTailscale() {
            try {
                Intent i = getPackageManager().getLaunchIntentForPackage("com.tailscale.ipn");
                if (i != null) startActivity(i);
            } catch (Exception ignored) {}
        }
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        RelayService.clearUiListener(uiListener);
        handler.removeCallbacks(hourlyUpdate);
        handler.removeCallbacks(drain);
        handler.removeCallbacksAndMessages(null);
        if (web != null) {
            web.removeJavascriptInterface("Android");
            web.stopLoading();
            web.destroy();
            web = null;
        }
        super.onDestroy();
    }
}
