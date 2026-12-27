package com.synci.app;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;

public class SynciService extends Service {
    private static volatile boolean ready = false;
    private static RelayServer server;
    private PowerManager.WakeLock wakeLock;

    public static boolean isReady() {
        return ready && server != null;
    }

    public static void start(Context ctx) {
        Intent i = new Intent(ctx, SynciService.class);
        if (Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i);
        else ctx.startService(i);
    }

    @Override
    public void onCreate() {
        super.onCreate();
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null && nm.getNotificationChannel(Protocol.CHANNEL_ID) == null) {
            nm.createNotificationChannel(new NotificationChannel(Protocol.CHANNEL_ID, "synci", NotificationManager.IMPORTANCE_LOW));
        }
        Notification n = new Notification.Builder(this, Protocol.CHANNEL_ID)
                .setContentTitle(Protocol.FOREGROUND_TITLE)
                .setContentText("relay active")
                .setSmallIcon(android.R.drawable.presence_online)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setCategory(Notification.CATEGORY_SERVICE)
                .build();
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
        } catch (Exception e) {
            ready = false;
        }
        RelayWatchdog.schedule(this);
        scheduleUptimeLog();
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
        if (!ready) {
            try {
                if (server == null) {
                    server = new RelayServer(new File(getFilesDir(), "clips"), Protocol.RELAY_PORT, path -> {
                        try (InputStream in = getAssets().open(path)) {
                            ByteArrayOutputStream out = new ByteArrayOutputStream();
                            byte[] buf = new byte[8192];
                            int r;
                            while ((r = in.read(buf)) >= 0) out.write(buf, 0, r);
                            return out.toByteArray();
                        }
                    }, BuildConfig.HARNESS);
                }
                server.start();
                ready = true;
            } catch (Exception ignored) {}
        }
        RelayWatchdog.schedule(this);
        return START_STICKY;
    }

    @Override
    public void onTaskRemoved(Intent rootIntent) {
        RelayWatchdog.scheduleSoon(this);
        super.onTaskRemoved(rootIntent);
    }

    @Override
    public void onDestroy() {
        ready = false;
        if (server != null) { server.stop(); server = null; }
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
