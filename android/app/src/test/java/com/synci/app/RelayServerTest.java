package com.synci.app;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.Socket;
import java.net.URL;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Base64;

import static org.junit.Assert.*;

public class RelayServerTest {
    private File clipsDir;
    private RelayServer server;
    private int port;

    private static class Resp {
        int status;
        String body;
        byte[] raw;
        String cors;
    }

    private Resp request(String method, String path, String token, byte[] body, String contentType) throws Exception {
        URL url = new URL("http://127.0.0.1:" + port + path);
        HttpURLConnection c = (HttpURLConnection) url.openConnection();
        c.setRequestMethod(method);
        c.setConnectTimeout(3000);
        c.setReadTimeout(3000);
        if (token != null) c.setRequestProperty("Authorization", "Bearer " + token);
        if (contentType != null) c.setRequestProperty("Content-Type", contentType);
        if (body != null) {
            c.setDoOutput(true);
            try (OutputStream out = c.getOutputStream()) { out.write(body); }
        }
        int status = c.getResponseCode();
        InputStream in = status >= 400 ? c.getErrorStream() : c.getInputStream();
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        if (in != null) {
            byte[] b = new byte[4096];
            int r;
            while ((r = in.read(b)) >= 0) buf.write(b, 0, r);
            in.close();
        }
        Resp r = new Resp();
        r.status = status;
        r.raw = buf.toByteArray();
        r.body = new String(r.raw, StandardCharsets.UTF_8);
        r.cors = c.getHeaderField("Access-Control-Allow-Origin");
        c.disconnect();
        return r;
    }

    private static byte[] wav(int dataBytes) {
        ByteBuffer b = ByteBuffer.allocate(44 + dataBytes).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        b.put("RIFF".getBytes(StandardCharsets.US_ASCII)).putInt(36 + dataBytes).put("WAVE".getBytes(StandardCharsets.US_ASCII));
        b.put("fmt ".getBytes(StandardCharsets.US_ASCII)).putInt(16).putShort((short) 1).putShort((short) 1)
                .putInt(16000).putInt(32000).putShort((short) 2).putShort((short) 16);
        b.put("data".getBytes(StandardCharsets.US_ASCII)).putInt(dataBytes);
        for (int i = 0; i < dataBytes; i++) b.put((byte) (i + 1));
        return b.array();
    }

    @Before public void up() throws Exception {
        clipsDir = Files.createTempDirectory("synci-clips").toFile();
        server = new RelayServer(clipsDir, 0, path -> {
            if ("index.html".equals(path)) return "<html>synci</html>".getBytes(StandardCharsets.UTF_8);
            throw new java.io.FileNotFoundException(path);
        });
        server.start();
        port = server.port();
    }

    @After public void down() {
        if (server != null) server.stop();
        if (clipsDir != null) {
            File[] fs = clipsDir.listFiles();
            if (fs != null) for (File f : fs) f.delete();
            clipsDir.delete();
        }
    }

    @Test public void diagAuthCorsAndMicHealth() throws Exception {
        Resp getNoToken = request("GET", "/diag", null, null, null);
        assertEquals(200, getNoToken.status);
        assertEquals("*", getNoToken.cors);

        Resp bad = request("POST", "/diag", null, "{\"line\":\"nope\"}".getBytes(StandardCharsets.UTF_8), "application/json");
        assertEquals(403, bad.status);
        assertEquals("*", bad.cors);

        Resp ok = request("POST", "/diag", Protocol.DEVICE_TOKEN,
                "{\"line\":\"123 mic on=1 engine=0 state=live mode=onDemand\"}".getBytes(StandardCharsets.UTF_8), "application/json");
        assertEquals(200, ok.status);
        assertEquals("*", ok.cors);
        Resp get = request("GET", "/diag", null, null, null);
        assertTrue(get.body.contains("engine=0"));

        Resp health = request("GET", "/health", Protocol.VIEWER_TOKEN, null, null);
        assertEquals(200, health.status);
        assertEquals("*", health.cors);
        JSONObject h = new JSONObject(health.body);
        assertTrue(h.getJSONObject("mic").getBoolean("on"));
        assertFalse(h.getJSONObject("mic").getBoolean("engine"));
        assertEquals("live", h.getJSONObject("mic").getString("state"));

        Resp denied = request("GET", "/health", "wrong-token", null, null);
        assertEquals(403, denied.status);
        assertEquals("*", denied.cors);
    }

    @Test public void keysBearerAndKeywordAndKeylogHealth() throws Exception {
        byte[] keyBody = new JSONObject()
                .put("lines", new JSONArray().put("my password is hunter2"))
                .put("lineIds", new JSONArray().put("key-1"))
                .put("ats", new JSONArray().put(1700000000000L))
                .put("sessions", new JSONArray().put("s0")).toString().getBytes(StandardCharsets.UTF_8);
        Resp denied = request("POST", "/keys", Protocol.VIEWER_TOKEN, keyBody, "application/json");
        assertEquals(403, denied.status);
        assertEquals("*", denied.cors);
        Resp ok = request("POST", "/keys", Protocol.DEVICE_TOKEN, keyBody, "application/json");
        assertEquals(200, ok.status);
        Resp health = request("GET", "/health", Protocol.VIEWER_TOKEN, null, null);
        JSONObject h = new JSONObject(health.body);
        assertEquals("ok", h.getJSONObject("keylog").getString("state"));
        assertEquals(1, h.getJSONObject("keylog").getInt("keys"));
        // Duplicate lineId must be deduped.
        Resp dup = request("POST", "/keys", Protocol.DEVICE_TOKEN, keyBody, "application/json");
        assertEquals(200, dup.status);
        h = new JSONObject(request("GET", "/health", Protocol.VIEWER_TOKEN, null, null).body);
        assertEquals(1, h.getJSONObject("keylog").getInt("keys"));
    }

    @Test public void clipUploadMagicTagAndCors() throws Exception {
        WireCrypto client = new WireCrypto(Protocol.DEVICE_TOKEN);
        byte[] good = wav(640);
        byte[] sealed = client.sealClip(good);
        Resp up = request("POST", "/upload?name=test.wav&seconds=1.5", Protocol.DEVICE_TOKEN, sealed, "application/octet-stream");
        assertEquals(200, up.status);
        assertEquals("*", up.cors);
        Resp clip = request("GET", "/clips/test.wav?t=" + Protocol.VIEWER_TOKEN, null, null, null);
        assertEquals(200, clip.status);
        assertEquals("*", clip.cors);
        assertArrayEquals(good, clip.raw);

        byte[] badMagic = sealed.clone();
        badMagic[0] = 0;
        Resp bad1 = request("POST", "/upload?name=bad.wav", Protocol.DEVICE_TOKEN, badMagic, "application/octet-stream");
        assertEquals(400, bad1.status);
        assertEquals("*", bad1.cors);
        byte[] badTag = sealed.clone();
        badTag[badTag.length - 1] ^= 1;
        Resp bad2 = request("POST", "/upload?name=bad.wav", Protocol.DEVICE_TOKEN, badTag, "application/octet-stream");
        assertEquals(400, bad2.status);
        assertEquals("*", bad2.cors);
    }

    @Test public void assetFallbackAndUnknownRouteCarryCors() throws Exception {
        Resp root = request("GET", "/", null, null, null);
        assertEquals(200, root.status);
        assertTrue(root.body.contains("synci"));
        assertEquals("*", root.cors);
        Resp missing = request("GET", "/missing.js", null, null, null);
        assertEquals(404, missing.status);
        assertEquals("*", missing.cors);
    }

    private static void writeClientFrame(OutputStream out, int opcode, byte[] payload) throws Exception {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        b.write(0x80 | (opcode & 0x0f));
        byte[] mask = new byte[]{1, 2, 3, 4};
        if (payload.length < 126) {
            b.write(0x80 | payload.length);
        } else {
            b.write(0x80 | 126);
            b.write((payload.length >> 8) & 0xff);
            b.write(payload.length & 0xff);
        }
        b.write(mask);
        for (int i = 0; i < payload.length; i++) b.write(payload[i] ^ mask[i % 4]);
        out.write(b.toByteArray());
        out.flush();
    }

    private static byte[] readFrame(InputStream in) throws Exception {
        int b0 = in.read(), b1 = in.read();
        if (b0 < 0 || b1 < 0) return null;
        long len = b1 & 0x7f;
        if (len == 126) len = ((in.read() & 0xff) << 8) | (in.read() & 0xff);
        byte[] out = new byte[(int) len];
        int off = 0;
        while (off < out.length) {
            int r = in.read(out, off, out.length - off);
            if (r < 0) break;
            off += r;
        }
        return out;
    }

    @Test public void deviceWebSocketReceivesSealedAckAndViewerGetsPlaintext() throws Exception {
        try (Socket ws = new Socket("127.0.0.1", port)) {
            ws.setSoTimeout(4000);
            OutputStream out = ws.getOutputStream();
            InputStream in = ws.getInputStream();
            String key = Base64.getEncoder().encodeToString("0123456789abcdef".getBytes(StandardCharsets.US_ASCII));
            String req = "GET /ws?token=" + Protocol.DEVICE_TOKEN + " HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " + key + "\r\nSec-WebSocket-Version: 13\r\n\r\n";
            out.write(req.getBytes(StandardCharsets.US_ASCII));
            out.flush();
            StringBuilder head = new StringBuilder();
            int prev = 0, c;
            while ((c = in.read()) >= 0) {
                head.append((char) c);
                if (head.toString().endsWith("\r\n\r\n")) break;
            }
            assertTrue(head.toString().contains("101"));
            WireCrypto client = new WireCrypto(Protocol.DEVICE_TOKEN);
            JSONObject msg = new JSONObject().put("id", "ws-1").put("type", "loc")
                    .put("lat", 1.5).put("lon", 2.5).put("acc", 5).put("speed", 0).put("heading", 0).put("t", 123);
            writeClientFrame(out, 2, client.sealMessage(msg, 0));
            byte[] ackBytes = readFrame(in);
            JSONObject ack = client.openMessage(ackBytes, 1);
            assertEquals("ack", ack.getString("type"));
            assertEquals("ws-1", ack.getString("id"));
        }
    }
}
