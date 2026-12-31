package com.synci.app;

import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInstaller;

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
    private static final int TIMEOUT_MS = 8000;
    private static final long MIN_APK_BYTES = 100L * 1024L;
    private static final AtomicBoolean running = new AtomicBoolean(false);

    private Updater() {}

    public static void check(Context ctx, boolean interactive) {
        if (ctx == null) return;
        if (!running.compareAndSet(false, true)) return;
        final Context app = ctx.getApplicationContext() != null ? ctx.getApplicationContext() : ctx;
        Thread t = new Thread(() -> {
            boolean failed = false;
            try {
                if (interactive) MainActivity.post(app, "Update", "Checking for update");
                long latest = fetchVersion();
                if (latest <= (long) BuildConfig.VERSION_CODE) return;
                File apk = new File(app.getFilesDir(), "update.apk");
                if (apk.exists()) apk.delete();
                downloadApk(app, apk, interactive);
                long len = apk.length();
                if (len < MIN_APK_BYTES) throw new IllegalStateException("apk too small");
                if (interactive) MainActivity.post(app, "Update", "Installing version " + latest);
                install(app, apk);
                apk.delete();
                MainActivity.post(app, "Update ready", "Version " + latest + " ready to install");
            } catch (Throwable e) {
                failed = true;
            } finally {
                running.set(false);
            }
            if (failed && interactive) {
                MainActivity.post(app, "Update failed", "update failed");
            }
        }, "synci-updater");
        t.start();
    }

    private static long fetchVersion() throws Exception {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(VERSION_URL).openConnection();
            c.setConnectTimeout(TIMEOUT_MS);
            c.setReadTimeout(TIMEOUT_MS);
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
            c.setConnectTimeout(TIMEOUT_MS);
            c.setReadTimeout(TIMEOUT_MS);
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
                            MainActivity.post(ctx, "Update", "Downloading " + pct + "%");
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
            Intent launch = new Intent(ctx, MainActivity.class);
            launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            PendingIntent pi = PendingIntent.getActivity(ctx, 0, launch,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            session.commit(pi.getIntentSender());
            committed = true;
        } finally {
            if (session != null) session.close();
            if (!committed) {
                try { installer.abandonSession(id); } catch (Exception ignored) {}
            }
        }
    }
}
