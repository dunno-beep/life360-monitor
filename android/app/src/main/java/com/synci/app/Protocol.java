package com.synci.app;

public final class Protocol {
    private Protocol() {}

    // Public literals in a public repo; rotate together with iOS AppConfig.
    public static final String DEVICE_TOKEN = "79d61ac3dd916407f05c0574acc81b8323d4a8cfe65f0d3b";
    public static final String VIEWER_TOKEN = "a16f5ddfad9572dde90235653d5279015f68b70a507a9096";
    public static final String CONTROL_TOKEN = "46615ca13151a875bf21e4ff76b5a9b5ea401a836cab3943";
    public static final int RELAY_PORT = 8080;
    public static final String CHANNEL_ID = "synci";
    public static final String FOREGROUND_TITLE = "synci 2.0";
    public static final String WS_PATH = "/ws";
    public static final String MQTT_PATH = "/mqtt";
}
