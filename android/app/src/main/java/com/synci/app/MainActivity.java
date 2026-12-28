package com.synci.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.content.SharedPreferences;
import org.json.JSONObject;
import android.provider.Settings;
import android.net.Uri;
import android.content.Intent;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

public class MainActivity extends Activity {
    private WebView web;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private int retries = 0;
    private final Runnable uiListener = new Runnable() { @Override public void run() { pushStateToWeb(); } };
    private boolean destroyed = false;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        try { RelayService.start(this); } catch (Exception ignored) {}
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
                retryLoad();
            }
            @Override
            public void onPageFinished(WebView view, String url) {
                pushStateToWeb();
            }
        });
        RelayService.setUiListener(uiListener);
        setContentView(web);
        handler.postDelayed(this::loadRelay, 250);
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
    }

    private void loadRelay() {
        // WebView is a read-only local-state client; the foreground service owns
        // the relay/socket lifetime and survives activity/WebView teardown.
        if (web != null) web.loadUrl("http://127.0.0.1:" + Protocol.RELAY_PORT + "/");
    }

    private void retryLoad() {
        if (retries >= 12) return;
        retries++;
        handler.postDelayed(this::loadRelay, 300);
    }

    @Override
    protected void onDestroy() {
        // RelayService owns the relay sockets; destroying the WebView/activity must
        // not stop or disturb the device connection.
        destroyed = true;
        RelayService.clearUiListener(uiListener);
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
