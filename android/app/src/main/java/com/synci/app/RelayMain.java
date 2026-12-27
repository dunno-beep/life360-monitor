package com.synci.app;

import java.io.File;

/** Standalone JVM entry point for the real embedded RelayServer (server tests/acceptance). */
public final class RelayMain {
    private RelayMain() {}

    public static void main(String[] args) throws Exception {
        int port = args.length > 0 ? Integer.parseInt(args[0]) : 8080;
        File clips = new File(args.length > 1 ? args[1]
                : System.getProperty("java.io.tmpdir") + File.separator + "synci-real-clips");
        RelayServer server = new RelayServer(clips, port, null);
        server.start();
        System.out.println("REAL_RELAY_READY " + server.port());
        System.out.flush();
        Thread.sleep(Long.MAX_VALUE);
    }
}
