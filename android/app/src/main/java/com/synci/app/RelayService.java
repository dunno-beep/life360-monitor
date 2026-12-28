package com.synci.app;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.IBinder;
import android.os.PowerManager;
import android.os.UserManager;
import android.content.BroadcastReceiver;
import android.content.IntentFilter;
import android.os.Build;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;

public class RelayService extends Service {
    private static volatile boolean ready = false;
    private static RelayServer server;
    private static volatile Runnable uiListener;
    private static final android.os.Handler MAIN = new android.os.Handler(android.os.Looper.getMainLooper());
    private String lastNotificationText = "";
    private PowerManager.WakeLock wakeLock;
    private BroadcastReceiver unlockReceiver;
    private boolean receiverRegistered = false;

    public static boolean isReady() {
        return ready && server != null;
    }

    public static void setUiListener(Runnable r) { uiListener = r; }

    public static void clearUiListener(Runnable r) { if (uiListener == r) uiListener = null; }

    public static String stateJson() {
        RelayServer s = server;
        if (s == null) return "{}";
        try { return s.uiState().toString(); } catch (Exception e) { return "{}"; }
    }

    public static boolean sendRaw(String json) {
        RelayServer s = server;
        if (s == null) return false;
        try {
            org.json.JSONObject obj = new org.json.JSONObject(json);
            return s.sendCommandToDevice(obj);
        } catch (Exception e) {
            return false;
        }
    }

    public static boolean sendCommand(String cmd, int seconds) {
        RelayServer s = server;
        if (s == null) return false;
        try {
            org.json.JSONObject m = new org.json.JSONObject();
            m.put("type", "cmd");
            m.put("cmd", cmd);
            m.put("id", "ui-" + System.nanoTime());
            if (seconds > 0) m.put("seconds", seconds);
            return s.sendCommandToDevice(m);
        } catch (Exception e) { return false; }
    }

    public static void start(Context ctx) {
        Intent i = new Intent(ctx, RelayService.class);
        if (Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i);
        else ctx.startService(i);
    }

    @Override
    public void onCreate() {
        super.onCreate();
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null && nm.getNotificationChannel(Protocol.CHANNEL_ID) == null) {
            NotificationChannel ch = new NotificationChannel(Protocol.CHANNEL_ID, "synci", NotificationManager.IMPORTANCE_LOW);
            ch.setSound(null, null);
            ch.enableVibration(false);
            ch.setShowBadge(false);
            nm.createNotificationChannel(ch);
        }
        Notification n = buildNotification("relay: locked");
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        } else {
            startForeground(1, n);
        }
        PowerManager pm = getSystemService(PowerManager.class);
        if (pm != null) {
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "synci:relay");
            wakeLock.acquire();
        }
        unlockReceiver = new BroadcastReceiver() {
            @Override public void onReceive(Context context, Intent intent) {
                if (intent != null && Intent.ACTION_USER_UNLOCKED.equals(intent.getAction())) startServerIfNeeded();
            }
        };
        IntentFilter uf = new IntentFilter(Intent.ACTION_USER_UNLOCKED);
        try { registerReceiver(unlockReceiver, uf); receiverRegistered = true; } catch (Exception ignored) {}
        startServerIfNeeded();
        RelayWatchdog.schedule(this);
        scheduleUptimeLog();
    }

    private boolean userUnlocked() {
        try {
            UserManager um = getSystemService(UserManager.class);
            return um == null || um.isUserUnlocked();
        } catch (Exception e) { return false; }
    }

    private synchronized void startServerIfNeeded() {
        if (server != null || ready) return;
        if (!userUnlocked()) return;
        try {
            server = new RelayServer(new File(getFilesDir(), "clips"), Protocol.RELAY_PORT, path -> {
                try (InputStream in = getAssets().open(path)) {
                    ByteArrayOutputStream out = new ByteArrayOutputStream();
                    byte[] buf = new byte[8192];
                    int r;
                    while ((r = in.read(buf)) >= 0) out.write(buf, 0, r);
                    return out.toByteArray();
                }
            }, BuildConfig.HARNESS);
            server.start();
            ready = true;
            server.setStateListener(new Runnable() { @Override public void run() { updateNotificationAndUi(); } });
            updateNotificationAndUi();
            RelayWatchdog.schedule(this); // re-arm after unlock; locked alarms may be skipped
        } catch (Exception e) {
            ready = false;
        }
    }

    private Notification buildNotification(String text) {
        return new Notification.Builder(this, Protocol.CHANNEL_ID)
                .setContentTitle(Protocol.FOREGROUND_TITLE)
                .setContentText(text)
                .setSmallIcon(android.R.drawable.presence_online)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setCategory(Notification.CATEGORY_SERVICE)
                .build();
    }

    private void updateNotificationAndUi() {
        final RelayServer s = server;
        if (s == null) return;
        final String text = s.statusText();
        MAIN.post(new Runnable() {
            @Override public void run() {
                try {
                    if (!text.equals(lastNotificationText)) {
                        lastNotificationText = text;
                        NotificationManager nm = getSystemService(NotificationManager.class);
                        if (nm != null) nm.notify(1, buildNotification(text));
                    }
                } catch (Exception ignored) {}
                Runnable l = uiListener;
                if (l != null) l.run();
            }
        });
    }

    private void scheduleUptimeLog() {
        android.os.Handler h = new android.os.Handler(android.os.Looper.getMainLooper());
        h.postDelayed(new Runnable() {
            @Override public void run() {
                if (server != null && ready) {
                    try { server.logUptime(); } catch (Exception ignored) {}
                    h.postDelayed(this, 60000L);
                }
            }
        }, 60000L);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        startServerIfNeeded();
        RelayWatchdog.schedule(this);
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        ready = false;
        if (receiverRegistered && unlockReceiver != null) { try { unregisterReceiver(unlockReceiver); } catch (Exception ignored) {} }
        receiverRegistered = false;
        if (server != null) { server.setStateListener(null); server.stop(); server = null; }
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
