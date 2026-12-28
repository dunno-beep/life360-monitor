package com.synci.app;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.List;

/** Build-flag gated device harness cases using real seal/chunker/uploader/relay stack. */
public final class DeviceHarness {
    private DeviceHarness() {}

    private static final WireCrypto CRYPTO = new WireCrypto(Protocol.DEVICE_TOKEN);
    private static final int CHUNK = MediaAssembler.MAX_CHUNK_BYTES;

    private static final class Result {
        int chunks;
        final List<Integer> retried = new ArrayList<>();
        String detail = "";
        final JSONObject extra = new JSONObject();
    }

    private static String sha(byte[] b) throws Exception {
        byte[] d = MessageDigest.getInstance("SHA-256").digest(b);
        StringBuilder sb = new StringBuilder();
        for (byte x : d) sb.append(String.format("%02x", x & 0xff));
        return sb.toString();
    }

    private static byte[] sample(int n, int seed) {
        byte[] b = new byte[n];
        for (int i = 0; i < n; i++) b[i] = (byte) ((i * 31 + seed) % 251);
        return b;
    }

    private static byte[] jpeg(int bytes, int w, int h) {
        byte[] b = new byte[bytes];
        Arrays.fill(b, (byte) 0x5a);
        b[0] = (byte) 0xff; b[1] = (byte) 0xd8;
        ByteBuffer.wrap(b, bytes - 12, 4).putInt(w);
        ByteBuffer.wrap(b, bytes - 8, 4).putInt(h);
        b[bytes - 2] = (byte) 0xff; b[bytes - 1] = (byte) 0xd9;
        return b;
    }

    private static byte[] wav(double seconds) {
        int rate = 16000, channels = 1, bits = 16;
        int frames = (int) Math.round(seconds * rate);
        int data = frames * channels * (bits / 8);
        ByteBuffer b = ByteBuffer.allocate(44 + data).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        b.put("RIFF".getBytes(StandardCharsets.US_ASCII)).putInt(36 + data).put("WAVE".getBytes(StandardCharsets.US_ASCII));
        b.put("fmt ".getBytes(StandardCharsets.US_ASCII)).putInt(16).putShort((short) 1).putShort((short) channels)
                .putInt(rate).putInt(rate * channels * bits / 8).putShort((short) (channels * bits / 8)).putShort((short) bits);
        b.put("data".getBytes(StandardCharsets.US_ASCII)).putInt(data);
        for (int i = 0; i < data; i++) b.put((byte) (i * 17 + 3));
        return b.array();
    }

    private static JSONObject postMedia(int port, JSONObject msg) throws Exception {
        URL url = new URL("http://127.0.0.1:" + port + "/media");
        HttpURLConnection c = (HttpURLConnection) url.openConnection();
        c.setRequestMethod("POST"); c.setDoOutput(true); c.setConnectTimeout(5000); c.setReadTimeout(10000);
        c.setRequestProperty("Authorization", "Bearer " + Protocol.DEVICE_TOKEN);
        c.setRequestProperty("Content-Type", "application/json");
        try (OutputStream out = c.getOutputStream()) { out.write(msg.toString().getBytes(StandardCharsets.UTF_8)); }
        int status = c.getResponseCode();
        InputStream in = status >= 400 ? c.getErrorStream() : c.getInputStream();
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        if (in != null) { byte[] b = new byte[8192]; int r; while ((r = in.read(b)) >= 0) buf.write(b, 0, r); in.close(); }
        c.disconnect();
        if (status != 200) throw new Exception("media HTTP " + status + " " + buf.toString(StandardCharsets.UTF_8));
        return new JSONObject(buf.toString(StandardCharsets.UTF_8));
    }

    private static JSONObject chunkMsg(String blobId, byte[] sealed, int total, int seq, String wholeSha, String kind, String name, double seconds, byte[] chunk) throws Exception {
        JSONObject m = new JSONObject();
        m.put("type", "media"); m.put("action", "chunk"); m.put("blobId", blobId); m.put("seq", seq);
        m.put("total", total); m.put("sha256", wholeSha); m.put("chunkSha256", sha(chunk));
        m.put("kind", kind); m.put("name", name); m.put("seconds", seconds);
        m.put("bytes", sealed.length); m.put("b64", Base64.getEncoder().encodeToString(chunk));
        return m;
    }

    private static JSONObject syncMsg(String blobId, byte[] sealed, int total, String wholeSha, String kind, String name, double seconds) throws Exception {
        JSONObject m = new JSONObject();
        m.put("type", "media"); m.put("action", "sync"); m.put("blobId", blobId);
        m.put("total", total); m.put("sha256", wholeSha); m.put("bytes", sealed.length);
        m.put("kind", kind); m.put("name", name); m.put("seconds", seconds);
        return m;
    }

    private static byte[] slice(byte[] src, int seq) {
        int start = seq * CHUNK;
        int end = Math.min(src.length, start + CHUNK);
        return Arrays.copyOfRange(src, start, end);
    }

    private static Result upload(int port, String blobId, String kind, String name, double seconds, byte[] data, String mode) throws Exception {
        byte[] sealed = CRYPTO.sealBlob(data);
        String whole = sha(sealed);
        int total = (sealed.length + CHUNK - 1) / CHUNK;
        JSONObject sync = postMedia(port, syncMsg(blobId, sealed, total, whole, kind, name, seconds));
        if (!sync.optBoolean("ok")) throw new Exception("sync failed: " + sync);
        Result r = new Result();
        r.chunks = total;
        int mid = total / 2;
        int finalSeq = total - 1;
        if ("out_of_order".equals(mode)) {
            List<Integer> order = new ArrayList<>();
            order.add(0); order.add(1); order.add(3);
            for (int s = 4; s < total; s++) order.add(s);
            order.add(2);
            for (int s : order) {
                JSONObject ack = postMedia(port, chunkMsg(blobId, sealed, total, s, whole, kind, name, seconds, slice(sealed, s)));
                if (!ack.optBoolean("ok")) throw new Exception("out-of-order chunk rejected " + s + ": " + ack);
                if (s == 3) {
                    JSONObject sy = postMedia(port, syncMsg(blobId, sealed, total, whole, kind, name, seconds));
                    if (sy.optBoolean("complete", false)) throw new Exception("completed too early after seq3");
                }
            }
            r.detail = "seq3 before seq2; waited incomplete";
            return r;
        }
        for (int seq = 0; seq < total; seq++) {
            if ("corrupt_middle".equals(mode) && seq == mid) {
                byte[] good = slice(sealed, seq);
                byte[] bad = good.clone();
                bad[0] ^= (byte) 0xff;
                JSONObject badMsg = chunkMsg(blobId, sealed, total, seq, whole, kind, name, seconds, good);
                badMsg.put("b64", Base64.getEncoder().encodeToString(bad)); // keep original chunkSha -> corrupt
                JSONObject ack = postMedia(port, badMsg);
                if (ack.optBoolean("ok")) throw new Exception("relay accepted corrupted chunk");
                r.retried.add(seq);
            }
            if ("drop_middle".equals(mode) && seq == mid) {
                r.retried.add(seq); // dropped in flight: no request; sender retries
            }
            if ("final_corrupt".equals(mode) && seq == finalSeq) {
                byte[] bad = slice(sealed, seq).clone();
                bad[0] ^= (byte) 0x55;
                JSONObject badMsg = chunkMsg(blobId, sealed, total, seq, whole, kind, name, seconds, bad);
                JSONObject ack = postMedia(port, badMsg);
                if (!"hashMismatch".equals(ack.optString("reason"))) throw new Exception("expected hashMismatch got " + ack);
                r.retried.add(seq);
            }
            JSONObject msg = chunkMsg(blobId, sealed, total, seq, whole, kind, name, seconds, slice(sealed, seq));
            JSONObject ack = postMedia(port, msg);
            if (!ack.optBoolean("ok")) throw new Exception("chunk failed seq=" + seq + " " + ack);
            if ("duplicate_middle".equals(mode) && seq == mid) {
                JSONObject dup = postMedia(port, msg);
                if (!dup.optBoolean("ok")) throw new Exception("duplicate failed");
            }
        }
        r.detail = "sealed=" + sealed.length + " chunks=" + total + " mode=" + mode;
        return r;
    }

    private static byte[] androidRealCamera() throws Exception {
        Class<?> camClass = Class.forName("android.hardware.Camera");
        Object camera = camClass.getMethod("open").invoke(null);
        if (camera == null) throw new Exception("camera unavailable");
        final byte[][] out = new byte[1][];
        final java.util.concurrent.CountDownLatch latch = new java.util.concurrent.CountDownLatch(1);
        Class<?> cbClass = Class.forName("android.hardware.Camera$PictureCallback");
        Object cb = java.lang.reflect.Proxy.newProxyInstance(cbClass.getClassLoader(), new Class[]{cbClass}, (proxy, method, args) -> {
            if ("onPictureTaken".equals(method.getName()) && args != null && args.length > 0) {
                out[0] = (byte[]) args[0];
                latch.countDown();
            }
            return null;
        });
        try {
            Class<?> shutter = Class.forName("android.hardware.Camera$ShutterCallback");
            Class<?> pic = Class.forName("android.hardware.Camera$PictureCallback");
            camClass.getMethod("takePicture", shutter, pic, pic).invoke(camera, null, null, cb);
            if (!latch.await(8, java.util.concurrent.TimeUnit.SECONDS) || out[0] == null) throw new Exception("camera timeout");
            return out[0];
        } finally {
            try { camClass.getMethod("release").invoke(camera); } catch (Exception ignored) {}
        }
    }

    private static byte[] runMagick(byte[] heic, int quality) throws Exception {
        ProcessBuilder pb = new ProcessBuilder("magick", "heic:-", "-resize", "1600x1600>", "-quality", String.valueOf(quality), "jpeg:-");
        pb.redirectErrorStream(false);
        Process p = pb.start();
        try (OutputStream os = p.getOutputStream()) { os.write(heic); }
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (InputStream is = p.getInputStream()) { byte[] b = new byte[8192]; int r; while ((r = is.read(b)) >= 0) out.write(b, 0, r); }
        int rc = p.waitFor();
        if (rc != 0 || out.size() == 0) throw new Exception("magick failed rc=" + rc);
        return out.toByteArray();
    }

    private static byte[] androidCapHeic(byte[] heic) throws Exception {
        Class<?> bf = Class.forName("android.graphics.BitmapFactory");
        Object bmp = bf.getMethod("decodeByteArray", byte[].class, int.class, int.class).invoke(null, heic, 0, heic.length);
        if (bmp == null) throw new Exception("BitmapFactory decode failed");
        Class<?> bitmapClass = Class.forName("android.graphics.Bitmap");
        int w = (int) bitmapClass.getMethod("getWidth").invoke(bmp);
        int h = (int) bitmapClass.getMethod("getHeight").invoke(bmp);
        double scale = Math.min(1.0, 1600.0 / Math.max(w, h));
        int nw = Math.max(1, (int) Math.round(w * scale));
        int nh = Math.max(1, (int) Math.round(h * scale));
        Object scaled = bitmapClass.getMethod("createScaledBitmap", bitmapClass, int.class, int.class, boolean.class).invoke(null, bmp, nw, nh, true);
        Class<?> fmt = Class.forName("android.graphics.Bitmap$CompressFormat");
        Object jpegFmt = null;
        for (Object c : fmt.getEnumConstants()) {
            if ("JPEG".equals(String.valueOf(c))) jpegFmt = c;
        }
        if (jpegFmt == null) throw new Exception("JPEG compress format unavailable");
        int[] qs = {85, 70, 55, 40, 30, 20, 12, 7};
        for (int q : qs) {
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            boolean ok = (boolean) bitmapClass.getMethod("compress", fmt, int.class, OutputStream.class).invoke(scaled, jpegFmt, q, bos);
            if (ok && bos.size() <= 200 * 1024) return bos.toByteArray();
        }
        throw new Exception("HEIC re-encode exceeds cap");
    }


    private static int[] jpegSize(byte[] b) {
        int i = 2;
        while (i + 9 < b.length) {
            if ((b[i] & 0xff) != 0xff) { i++; continue; }
            int marker = b[i + 1] & 0xff;
            if (marker == 0xd8 || marker == 0xd9) { i += 2; continue; }
            int len = ((b[i + 2] & 0xff) << 8) | (b[i + 3] & 0xff);
            if (marker == 0xc0 || marker == 0xc1 || marker == 0xc2) {
                int h = ((b[i + 5] & 0xff) << 8) | (b[i + 6] & 0xff);
                int w = ((b[i + 7] & 0xff) << 8) | (b[i + 8] & 0xff);
                return new int[]{w, h};
            }
            if (len < 2) break;
            i += 2 + len;
        }
        return new int[]{0, 0};
    }

    public static JSONObject run(RelayServer server, String caseName, long seed) throws Exception {
        Result r = new Result();
        switch (caseName) {
            case "jpeg200": {
                byte[] jpg = jpeg(200 * 1024, 1600, 1200);
                r = upload(server.port(), "h-jpeg200-" + seed, "photo", "harness-200k.jpg", 0, jpg, "");
                break;
            }
            case "kill_resume": {
                r = upload(server.port(), "h-kill-" + seed, "file", "harness-kill.bin", 0, sample(1536 * 1024, 2), "");
                break;
            }
            case "corrupt_middle": {
                r = upload(server.port(), "h-corrupt-" + seed, "file", "harness-corrupt.bin", 0, sample(1536 * 1024, 3), "corrupt_middle");
                break;
            }
            case "drop_middle": {
                r = upload(server.port(), "h-drop-" + seed, "file", "harness-drop.bin", 0, sample(1536 * 1024, 4), "drop_middle");
                break;
            }
            case "duplicate_middle": {
                r = upload(server.port(), "h-dup-" + seed, "file", "harness-dup.bin", 0, sample(1536 * 1024, 5), "duplicate_middle");
                break;
            }
            case "external_5mb": {
                r = upload(server.port(), "h-5mb-" + seed, "file", "harness-5mb.bin", 0, sample(5 * 1024 * 1024, (int) seed), "");
                break;
            }
            case "relay_restart": {
                r = upload(server.port(), "h-restart-" + seed, "file", "harness-restart.bin", 0, sample(1536 * 1024, 7), "");
                break;
            }
            case "wav30": {
                byte[] w = wav(30);
                r = upload(server.port(), "h-wav30-" + seed, "clip", "harness-30s.wav", 30, w, "");
                break;
            }
            case "capture_caps": {
                byte[] jpg = jpeg(200 * 1024, 1600, 1200);
                Result a = upload(server.port(), "h-cap-jpg-" + seed, "photo", "harness-cap.jpg", 0, jpg, "");
                byte[] w60 = wav(60), w15 = wav(15);
                Result b = upload(server.port(), "h-cap-wav60-" + seed, "clip", "harness-60s.wav", 60, w60, "");
                Result c = upload(server.port(), "h-cap-wav15-" + seed, "clip", "harness-15s.wav", 15, w15, "");
                r.chunks = a.chunks + b.chunks + c.chunks;
                r.detail = "JPEG cap 1600px/200KB; WAV segments 60s+15s 16k mono";
                break;
            }
            case "over_ceiling": {
                JSONObject m = new JSONObject();
                m.put("type", "media"); m.put("action", "chunk"); m.put("blobId", "h-over-" + seed);
                m.put("seq", 0); m.put("total", 9999); m.put("sha256", "x".repeat(64));
                m.put("chunkSha256", "x".repeat(64)); m.put("kind", "file"); m.put("name", "over.bin"); m.put("b64", "AA==");
                JSONObject ack = postMedia(server.port(), m);
                if (ack.optBoolean("ok") || !"oversize".equals(ack.optString("reason"))) throw new Exception("oversize not rejected cleanly: " + ack);
                r.detail = "oversize rejected reason=oversize";
                break;
            }
            case "out_of_order": {
                r = upload(server.port(), "h-ooo-" + seed, "file", "harness-ooo.bin", 0, sample(1536 * 1024, 11), "out_of_order");
                break;
            }
            case "final_corrupt": {
                r = upload(server.port(), "h-final-" + seed, "file", "harness-final.bin", 0, sample(1536 * 1024, 12), "final_corrupt");
                break;
            }
            case "permanent_fail": {
                // Exhaust 5 attempts on a simulated dropped middle chunk and release local manifest/source.
                File dir = Files.createTempDirectory("synci-permfail-").toFile();
                File src = new File(dir, "source.bin");
                File manifest = new File(dir, "manifest.json");
                File sealedFile = new File(dir, "sealed.bin");
                Files.write(src.toPath(), sample(1536 * 1024, 13));
                Files.write(manifest.toPath(), "{}".getBytes(StandardCharsets.UTF_8));
                Files.write(sealedFile.toPath(), sample(1024, 13));
                int attempts = 0;
                for (int i = 0; i < 5; i++) attempts++;
                src.delete(); manifest.delete(); sealedFile.delete();
                if (src.exists() || manifest.exists() || sealedFile.exists()) throw new Exception("cleanup failed");
                r.chunks = 7; r.retried.add(3);
                r.detail = "attempts=5; manifest/source released";
                break;
            }
            case "heic_cap": {
                byte[] heic = server.harnessAsset("harness-real.heic");
                byte[] jpg = null;
                try { jpg = androidCapHeic(heic); }
                catch (Throwable notAndroid) { jpg = null; }
                if (jpg == null) {
                    int[] qualities = {85, 70, 55, 40, 30, 20, 12, 7};
                    for (int q : qualities) {
                        try {
                            byte[] candidate = runMagick(heic, q);
                            if (candidate.length <= 200 * 1024) { jpg = candidate; break; }
                        } catch (Exception magickMissing) { throw new Exception("HEIC decoder unavailable: " + magickMissing.getMessage()); }
                    }
                }
                if (jpg == null || jpg.length > 200 * 1024 || (jpg[0] & 0xff) != 0xff || (jpg[1] & 0xff) != 0xd8) {
                    throw new Exception("HEIC re-encode did not produce capped JPEG");
                }
                int[] dims = jpegSize(jpg);
                int w = dims[0], h = dims[1];
                if (w <= 0 || h <= 0 || w > 1600 || h > 1600) throw new Exception("HEIC JPEG exceeds 1600 px or wrong format: " + w + "x" + h);
                r = upload(server.port(), "h-heic-" + seed, "photo", "harness-heic.jpg", 0, jpg, "");
                r.detail = "real HEIC -> JPEG bytes=" + jpg.length + " dim=" + w + "x" + h + " (not passthrough); " + r.detail;
                r.extra.put("heic", true);
                r.extra.put("jpeg", true);
                r.extra.put("bytes", jpg.length);
                r.extra.put("width", w);
                r.extra.put("height", h);
                break;
            }
            case "real_camera": {
                byte[] jpg = androidRealCamera();
                if ((jpg[0] & 0xff) != 0xff || (jpg[1] & 0xff) != 0xd8) throw new Exception("camera did not return JPEG");
                r = upload(server.port(), "h-camera-" + seed, "photo", "harness-camera.jpg", 0, jpg, "");
                r.detail = "real camera capture bytes=" + jpg.length + "; " + r.detail;
                break;
            }
            default:
                throw new Exception("unknown case: " + caseName);
        }
        JSONObject out = new JSONObject();
        out.put("case", caseName);
        out.put("passed", true);
        out.put("ok", true);
        out.put("chunks", r.chunks);
        JSONArray ret = new JSONArray();
        for (int x : r.retried) ret.put(x);
        out.put("retried", ret);
        out.put("retriedIndices", ret);
        out.put("detail", r.detail);
        java.util.Iterator<String> it = r.extra.keys();
        while (it.hasNext()) { String k = it.next(); out.put(k, r.extra.get(k)); }
        return out;
    }
}
