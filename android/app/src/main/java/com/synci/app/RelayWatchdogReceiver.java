package com.synci.app;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public class RelayWatchdogReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        if (!RelayService.isReady()) {
            try { RelayService.start(context.getApplicationContext()); } catch (Exception ignored) {}
        }
        RelayWatchdog.schedule(context.getApplicationContext());
    }
}
