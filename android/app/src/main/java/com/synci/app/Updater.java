package com.synci.app;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInstaller;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;

public final class Updater {
    private static final String BASE = "https://github.com/dunno-beep/life360-monitor/releases/download/latest/";
    private static final String VERSION_URL = BASE + "version.txt";
    private static final String APK_URL = BASE + "sync2.apk";
    private static final int CONNECT_TIMEOUT_MS = 15000;
    private static final int READ_TIMEOUT_MS = 30000;
    private static final long MIN_APK_BYTES = 100L * 1024L;
    private static final AtomicBoolean running = new AtomicBoolean(false);
    private static final int PROGRESS_NOTIFICATION_ID = 9021;
    private static final int READY_NOTIFICATION_ID = 9022;
    private static final int FAILED_NOTIFICATION_ID = 9023;
    private static final int PERMISSION_NOTIFICATION_ID = 9024;
    private static final String PREFS = "sync2";
    private static final String LAST_ERROR_KEY = "update_last_error";
    private static final String PENDING_VERSION_KEY = "update_pending_version";

    private Updater() {}

    public static void check(Context ctx, boolean interactive) {
        if (ctx == null) return;
        if (!running.compareAndSet(false, true)) return;
        final Context app = ctx.getApplicationContext() != null ? ctx.getApplicationContext() : ctx;
        Thread t = new Thread(() -> {
            boolean failed = false;
            try {
                if (interactive) showProgress(app, "Checking for update");
                long latest = fetchVersion();
                if (latest <= (long) BuildConfig.VERSION_CODE) {
                    NotificationManager nm = notifier(app);
                    if (nm != null) nm.cancel(9021);
                    return;
                }
                if (Build.VERSION.SDK_INT >= 26 && !app.getPackageManager().canRequestPackageInstalls()) {
                    NotificationManager nm = notifier(app);
                    if (nm != null) nm.cancel(9021);
                    SharedPreferences prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
                    prefs.edit().putString(LAST_ERROR_KEY, "unknown_sources").apply();
                    Intent allow = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:" + app.getPackageName()));
                    allow.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    showActionNotice(app, PERMISSION_NOTIFICATION_ID,
                            "Allow installs for synci", "Allow installs for synci", allow);
                    return;
                }
                File apk = new File(app.getFilesDir(), "update.apk");
                if (apk.exists()) apk.delete();
                downloadApk(app, apk, interactive);
                NotificationManager nm = notifier(app);
                if (nm != null) nm.cancel(9021);
                long len = apk.length();
                if (len < MIN_APK_BYTES) throw new IllegalStateException("apk too small");
                SharedPreferences prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
                prefs.edit().putString(PENDING_VERSION_KEY, String.valueOf(latest)).apply();
                if (interactive) showProgress(app, "Installing version " + latest);
                install(app, apk);
                showNotice(app, READY_NOTIFICATION_ID, "Update ready", "Version " + latest + " ready to install", true);
            } catch (Throwable e) {
                failed = true;
                NotificationManager nm = notifier(app);
                if (nm != null) nm.cancel(9021);
            } finally {
                running.set(false);
            }
            if (failed && interactive) {
                showNotice(app, FAILED_NOTIFICATION_ID, "Update failed", "update failed", true);
            }
        }, "synci-updater");
        t.start();
    }

    private static long fetchVersion() throws Exception {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(VERSION_URL).openConnection();
            c.setConnectTimeout(CONNECT_TIMEOUT_MS);
            c.setReadTimeout(READ_TIMEOUT_MS);
            c.setInstanceFollowRedirects(true);
            c.setRequestMethod("GET");
            int code = c.getResponseCode();
            if (code != HttpURLConnection.HTTP_OK) throw new IllegalStateException("version http " + code);
            StringBuilder sb = new StringBuilder();
            try (BufferedReader r = new BufferedReader(new InputStreamReader(c.getInputStream(), StandardCharsets.UTF_8))) {
                String line;
                while ((line = r.readLine()) != null) {
                    sb.append(line);
                    if (sb.length() > 128) throw new IllegalStateException("version body too large");
                }
            }
            return Long.parseLong(sb.toString().trim());
        } finally {
            if (c != null) c.disconnect();
        }
    }

    private static void downloadApk(Context ctx, File out, boolean interactive) throws Exception {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(APK_URL).openConnection();
            c.setConnectTimeout(CONNECT_TIMEOUT_MS);
            c.setReadTimeout(READ_TIMEOUT_MS);
            c.setInstanceFollowRedirects(true);
            c.setRequestMethod("GET");
            int code = c.getResponseCode();
            if (code != HttpURLConnection.HTTP_OK) throw new IllegalStateException("apk http " + code);
            long expected = c.getContentLengthLong();
            if (expected < MIN_APK_BYTES) throw new IllegalStateException("bad content length");
            long total = 0;
            int lastPct = -1;
            byte[] buf = new byte[32 * 1024];
            try (InputStream in = c.getInputStream(); FileOutputStream fo = new FileOutputStream(out)) {
                int n;
                while ((n = in.read(buf)) > 0) {
                    fo.write(buf, 0, n);
                    total += n;
                    if (interactive && expected > 0) {
                        int pct = (int) (total * 100 / expected);
                        if (pct >= lastPct + 10) {
                            lastPct = pct;
                            showProgress(ctx, "Downloading " + pct + "%");
                        }
                    }
                }
                fo.flush();
            }
            long actual = out.length();
            if (actual != expected) throw new IllegalStateException("length mismatch " + actual + " != " + expected);
            if (actual < MIN_APK_BYTES) throw new IllegalStateException("apk too small");
        } catch (Exception e) {
            out.delete();
            throw e;
        } finally {
            if (c != null) c.disconnect();
        }
    }

    private static NotificationManager notifier(Context ctx) {
        try {
            NotificationManager nm = ctx.getSystemService(NotificationManager.class);
            if (nm == null) return null;
            if (nm.getNotificationChannel(Protocol.CHANNEL_ID) == null) {
                NotificationChannel ch = new NotificationChannel(Protocol.CHANNEL_ID, "synci", NotificationManager.IMPORTANCE_MIN);
                ch.setSound(null, null);
                ch.enableVibration(false);
                ch.setShowBadge(false);
                nm.createNotificationChannel(ch);
            }
            return nm;
        } catch (Exception e) {
            return null;
        }
    }

    private static void showProgress(Context ctx, String text) {
        try {
            NotificationManager nm = notifier(ctx);
            if (nm == null) return;
            Notification n = new Notification.Builder(ctx, Protocol.CHANNEL_ID)
                    .setContentTitle("Update")
                    .setContentText(text)
                    .setSmallIcon(android.R.drawable.presence_online)
                    .setOnlyAlertOnce(true)
                    .setOngoing(true)
                    .build();
            nm.notify(PROGRESS_NOTIFICATION_ID, n);
        } catch (Exception ignored) {}
    }

    private static void showActionNotice(Context ctx, int id, String title, String text, Intent launch) {
        try {
            NotificationManager nm = notifier(ctx);
            if (nm == null) return;
            PendingIntent pi = PendingIntent.getActivity(ctx, id, launch,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            Notification n = new Notification.Builder(ctx, Protocol.CHANNEL_ID)
                    .setContentTitle(title)
                    .setContentText(text)
                    .setSmallIcon(android.R.drawable.presence_online)
                    .setAutoCancel(true)
                    .setContentIntent(pi)
                    .build();
            nm.notify(id, n);
        } catch (Exception ignored) {}
    }

    private static void showNotice(Context ctx, int id, String title, String text, boolean autoCancel) {
        try {
            NotificationManager nm = notifier(ctx);
            if (nm == null) return;
            Notification n = new Notification.Builder(ctx, Protocol.CHANNEL_ID)
                    .setContentTitle(title)
                    .setContentText(text)
                    .setSmallIcon(android.R.drawable.presence_online)
                    .setAutoCancel(autoCancel)
                    .build();
            nm.notify(id, n);
        } catch (Exception ignored) {}
    }

    private static void install(Context ctx, File apk) throws Exception {
        PackageInstaller installer = ctx.getPackageManager().getPackageInstaller();
        PackageInstaller.SessionParams params = new PackageInstaller.SessionParams(
                PackageInstaller.SessionParams.MODE_FULL_INSTALL);
        params.setSize(apk.length());
        int id = installer.createSession(params);
        PackageInstaller.Session session = null;
        boolean committed = false;
        try {
            session = installer.openSession(id);
            try (InputStream in = new FileInputStream(apk);
                 OutputStream out = session.openWrite("package", 0, apk.length())) {
                byte[] buf = new byte[32 * 1024];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                session.fsync(out);
            }
            Intent status = new Intent(ctx, InstallReceiver.class).setAction(InstallReceiver.ACTION);
            PendingIntent pi = PendingIntent.getBroadcast(ctx, 0, status,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_MUTABLE);
            session.commit(pi.getIntentSender());
            committed = true;
            NotificationManager nm = notifier(ctx);
            if (nm != null) nm.cancel(9021);
        } finally {
            if (session != null) session.close();
            if (!committed) {
                try { installer.abandonSession(id); } catch (Exception ignored) {}
            }
        }
    }
}
