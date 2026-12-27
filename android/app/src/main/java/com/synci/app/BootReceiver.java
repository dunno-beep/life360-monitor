package com.synci.app;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        String a = intent == null ? null : intent.getAction();
        if (!Intent.ACTION_BOOT_COMPLETED.equals(a) && !Intent.ACTION_MY_PACKAGE_REPLACED.equals(a)
                && !"android.intent.action.LOCKED_BOOT_COMPLETED".equals(a)) return;
        try { SynciService.start(context.getApplicationContext()); } catch (Exception ignored) {}
        RelayWatchdog.schedule(context.getApplicationContext());
    }
}
