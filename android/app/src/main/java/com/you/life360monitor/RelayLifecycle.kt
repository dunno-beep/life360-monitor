package com.you.life360monitor

/**
 * Pure relay service lifecycle/readiness state. Transport readiness depends only
 * on the foreground service being active and its local relay listener being bound;
 * it never depends on an Activity or WebView being attached.
 */
class RelayLifecycle {
    @Volatile private var serviceActive = false
    @Volatile private var serverBound = false
    @Volatile private var webViewAttached = false
    @Volatile private var activityStops = 0

    @Synchronized fun onServiceCreated() { serviceActive = true }
    @Synchronized fun onServerStarted() { if (serviceActive) serverBound = true }
    @Synchronized fun onServerStopped() { serverBound = false }
    @Synchronized fun onServiceDestroyed() {
        serviceActive = false
        serverBound = false
        webViewAttached = false
    }
    @Synchronized fun onWebViewAttached() { webViewAttached = true }
    @Synchronized fun onWebViewDetached() { webViewAttached = false }
    @Synchronized fun onActivityStopped() { activityStops += 1 }
    @Synchronized fun onActivityDestroyed() { activityStops += 1 }
    @Synchronized fun ready(): Boolean = serviceActive && serverBound && webViewAttached
    @Synchronized fun serviceActiveNow(): Boolean = serviceActive
    @Synchronized fun webViewAttachedNow(): Boolean = webViewAttached
    @Synchronized fun activityStopsCount(): Int = activityStops
}
