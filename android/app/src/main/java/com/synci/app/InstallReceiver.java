package com.synci.app;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInstaller;

import java.io.File;

public class InstallReceiver extends BroadcastReceiver {
    public static final String ACTION = "com.synci.app.action.INSTALL_STATUS";
    private static final int USER_ACTION_NOTIFICATION_ID = 9025;
    private static final int RESULT_NOTIFICATION_ID = 9026;

    @Override
    public void onReceive(Context context, Intent intent) {
        if (context == null || intent == null) return;
        int status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
        String message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE);
        if (message == null) message = "";
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            Intent confirm = intent.getParcelableExtra(Intent.EXTRA_INTENT);
            if (confirm != null) {
                confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                try {
                    context.startActivity(confirm);
                } catch (Exception e) {
                    showNotification(context, USER_ACTION_NOTIFICATION_ID,
                            "Tap to finish installing", "Tap to finish installing", confirm);
                }
            }
            return;
        }
        if (status == PackageInstaller.STATUS_SUCCESS) {
            SharedPreferences prefs = context.getSharedPreferences("sync2", Context.MODE_PRIVATE);
            new File(context.getFilesDir(), "update.apk").delete();
            NotificationManager nm = notifier(context);
            if (nm != null) nm.cancel(9021);
            String version = prefs.getString("update_pending_version", String.valueOf(BuildConfig.VERSION_CODE));
            prefs.edit().remove("update_last_error").apply();
            showNotification(context, RESULT_NOTIFICATION_ID, "Updated to " + version, "Updated to " + version, null);
            return;
        }
        String failText = "Update failed: " + message;
        SharedPreferences prefs = context.getSharedPreferences("sync2", Context.MODE_PRIVATE);
        prefs.edit().putString("update_last_error", failText).apply();
        showNotification(context, RESULT_NOTIFICATION_ID, failText, failText, null);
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

    private static void showNotification(Context context, int id, String title, String text, Intent contentIntent) {
        try {
            NotificationManager nm = notifier(context);
            if (nm == null) return;
            Notification.Builder b = new Notification.Builder(context, Protocol.CHANNEL_ID)
                    .setContentTitle(title)
                    .setContentText(text)
                    .setSmallIcon(android.R.drawable.presence_online)
                    .setAutoCancel(true);
            if (contentIntent != null) {
                PendingIntent pi = PendingIntent.getActivity(context, id, contentIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
                b.setContentIntent(pi);
            }
            nm.notify(id, b.build());
        } catch (Exception ignored) {}
    }
}
