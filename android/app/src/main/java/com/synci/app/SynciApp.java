package com.synci.app;

import android.app.Application;

public class SynciApp extends Application {
    @Override
    public void onCreate() {
        super.onCreate();
        try { RelayService.start(this); } catch (Exception ignored) {}
        RelayWatchdog.schedule(this);
    }
}
