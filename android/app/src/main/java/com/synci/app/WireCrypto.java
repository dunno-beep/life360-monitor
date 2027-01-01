package com.synci.app;

import org.json.JSONObject;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.Base64;
import java.util.function.Consumer;

import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

public final class WireCrypto {
    public static final byte[] CLIP_MAGIC = "S2CL".getBytes(StandardCharsets.US_ASCII);
    public static final int SEEN_LIMIT = 512;
    private final byte[] key;
    private final long[] next = new long[2];
    private final long[] high = new long[2];
    private final ArrayDeque<String> seen = new ArrayDeque<>();
    private final SecureRandom rng = new SecureRandom();
    private static volatile Consumer<String> logSink;

    public static void setLogSink(Consumer<String> sink) { logSink = sink; }

    private static void logLine(String line) {
        Consumer<String> sink = logSink;
        if (sink != null) {
            try { sink.accept(line); } catch (Exception ignored) {}
        }
    }

    public static class CryptoException extends Exception {
        public final String reason;
        public CryptoException(String reason) {
            super(reason);
            this.reason = reason;
        }
    }

    public static final class OpenedMessage {
        public final JSONObject object;
        public final boolean duplicate;
        public OpenedMessage(JSONObject object, boolean duplicate) {
            this.object = object;
            this.duplicate = duplicate;
        }
    }

    public WireCrypto(String token) {
        this.key = hkdf(token.getBytes(StandardCharsets.UTF_8), "sync2".getBytes(StandardCharsets.UTF_8), "wire");
    }

    public synchronized void resetSession() {
        high[0] = 0;
        high[1] = 0;
        seen.clear();
    }

    private static byte[] hkdf(byte[] ikm, byte[] salt, String info) {
        try {
            Mac extract = Mac.getInstance("HmacSHA256");
            extract.init(new SecretKeySpec(salt, "HmacSHA256"));
            byte[] prk = extract.doFinal(ikm);
            Mac expand = Mac.getInstance("HmacSHA256");
            expand.init(new SecretKeySpec(prk, "HmacSHA256"));
            expand.update(info.getBytes(StandardCharsets.UTF_8));
            expand.update((byte) 1);
            return Arrays.copyOf(expand.doFinal(), 32);
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }

    public static byte[] nonce(int direction, long counter) {
        long tagged = ((long) (direction & 1) << 63) | (counter & 0x7fffffffffffffffL);
        return ByteBuffer.allocate(12).putLong(tagged).putInt(0).array();
    }

    public byte[] sealMessage(JSONObject object, int direction) throws CryptoException {
        try {
            int dir = direction & 1;
            long counter;
            synchronized (this) {
                counter = next[dir] == Long.MAX_VALUE ? Long.MAX_VALUE : next[dir] + 1;
                next[dir] = counter;
            }
            byte[] nonce = nonce(dir, counter);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            byte[] ct = c.doFinal(object.toString().getBytes(StandardCharsets.UTF_8));
            ByteBuffer out = ByteBuffer.allocate(12 + ct.length);
            out.put(nonce).put(ct);
            return out.array();
        } catch (Exception e) {
            throw new CryptoException("seal failed");
        }
    }

    private static final class ClassifiedMessage {
        final JSONObject object;
        final long counter;
        final String id;
        final boolean duplicate;
        final boolean idSeen;
        ClassifiedMessage(JSONObject object, long counter, String id, boolean duplicate, boolean idSeen) {
            this.object = object;
            this.counter = counter;
            this.id = id;
            this.duplicate = duplicate;
            this.idSeen = idSeen;
        }
    }

    private ClassifiedMessage classify(byte[] frame, int expectedDirection) throws CryptoException {
        if (frame == null || frame.length < 12 + 16) throw new CryptoException("malformed");
        byte[] nonce = Arrays.copyOfRange(frame, 0, 12);
        ByteBuffer nb = ByteBuffer.wrap(nonce);
        long tagged = nb.getLong();
        int dir = (int) ((tagged >>> 63) & 1);
        long counter = tagged & 0x7fffffffffffffffL;
        int zero = nb.getInt();
        if (zero != 0) throw new CryptoException("malformed");
        int expected = expectedDirection & 1;
        if (dir != expected) throw new CryptoException("badDirection");
        long highWater = high[expected];
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            byte[] plain;
            try {
                plain = c.doFinal(frame, 12, frame.length - 12);
            } catch (Exception e) {
                throw new CryptoException("decryptFailed");
            }
            JSONObject obj = new JSONObject(new String(plain, StandardCharsets.UTF_8));
            String id = obj.optString("id", "");
            boolean seenId = !id.isEmpty() && seen.contains(id);
            if (seenId) {
                if (counter == highWater) return new ClassifiedMessage(obj, counter, id, true, true);
                if (counter > highWater) return new ClassifiedMessage(obj, counter, id, true, true);
                throw new CryptoException("duplicateId");
            }
            if (counter <= highWater) {
                high[expected] = 0;
                logLine("wire epochResync dir=" + expected + " counter=" + counter);
                high[expected] = counter;
                return new ClassifiedMessage(obj, counter, id, false, false);
            }
            return new ClassifiedMessage(obj, counter, id, false, false);
        } catch (CryptoException e) {
            throw e;
        } catch (Exception e) {
            throw new CryptoException("decryptFailed");
        }
    }

    public synchronized OpenedMessage openMessageDetailed(byte[] frame, int expectedDirection) throws CryptoException {
        ClassifiedMessage classified = classify(frame, expectedDirection);
        if (classified.duplicate) {
            return new OpenedMessage(classified.object, true);
        }
        high[expectedDirection & 1] = classified.counter;
        if (classified.idSeen) throw new CryptoException("duplicateId");
        return new OpenedMessage(classified.object, false);
    }

    public synchronized long highWater(int direction) {
        return high[direction & 1];
    }

    public synchronized void commitId(String id) {
        if (id == null || id.isEmpty()) return;
        if (!seen.contains(id)) seen.addLast(id);
        while (seen.size() > SEEN_LIMIT) seen.removeFirst();
    }

    public JSONObject openMessage(byte[] frame, int expectedDirection) throws CryptoException {
        OpenedMessage opened = openMessageDetailed(frame, expectedDirection);
        if (opened.duplicate) throw new CryptoException("duplicateId");
        commitId(opened.object.optString("id", ""));
        return opened.object;
    }

    // Whole blob sealed once; the direction-0 counter increments exactly once per blob.
    public byte[] sealBlob(byte[] plain) throws CryptoException {
        try {
            long counter;
            synchronized (this) {
                counter = next[0] == Long.MAX_VALUE ? Long.MAX_VALUE : next[0] + 1;
                next[0] = counter;
            }
            byte[] nonce = nonce(0, counter);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            byte[] ct = c.doFinal(plain);
            ByteBuffer out = ByteBuffer.allocate(12 + ct.length);
            out.put(nonce).put(ct);
            return out.array();
        } catch (Exception e) {
            throw new CryptoException("sealBlob failed");
        }
    }

    public byte[] openBlob(byte[] sealed) throws CryptoException {
        if (sealed == null || sealed.length < 12 + 16) throw new CryptoException("malformed");
        try {
            byte[] nonce = Arrays.copyOfRange(sealed, 0, 12);
            ByteBuffer nb = ByteBuffer.wrap(nonce);
            long tagged = nb.getLong();
            int dir = (int) ((tagged >>> 63) & 1);
            long counter = tagged & 0x7fffffffffffffffL;
            if (nb.getInt() != 0) throw new CryptoException("malformed");
            if (dir != 0) throw new CryptoException("badDirection");
            synchronized (this) {
                if (counter <= high[0]) throw new CryptoException("counterRegression");
            }
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            byte[] plain;
            try { plain = c.doFinal(sealed, 12, sealed.length - 12); }
            catch (Exception e) { throw new CryptoException("decryptFailed"); }
            synchronized (this) { high[0] = Math.max(high[0], counter); }
            return plain;
        } catch (CryptoException e) {
            throw e;
        } catch (Exception e) {
            throw new CryptoException("decryptFailed");
        }
    }

    public byte[] sealClip(byte[] wav) throws CryptoException {
        try {
            byte[] nonce = new byte[12];
            rng.nextBytes(nonce);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            byte[] ct = c.doFinal(wav);
            ByteBuffer out = ByteBuffer.allocate(4 + 12 + ct.length);
            out.put(CLIP_MAGIC).put(nonce).put(ct);
            return out.array();
        } catch (Exception e) {
            throw new CryptoException("clip seal failed");
        }
    }

    public byte[] openClip(byte[] blob) throws CryptoException {
        if (blob == null || blob.length < 4 + 12 + 16) throw new CryptoException("malformed");
        if (!Arrays.equals(Arrays.copyOfRange(blob, 0, 4), CLIP_MAGIC)) throw new CryptoException("badMagic");
        try {
            byte[] nonce = Arrays.copyOfRange(blob, 4, 16);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
            return c.doFinal(blob, 16, blob.length - 16);
        } catch (Exception e) {
            throw new CryptoException("decryptFailed");
        }
    }

    public static String base64(byte[] d) { return Base64.getEncoder().encodeToString(d); }
    public static byte[] unbase64(String s) { return Base64.getDecoder().decode(s); }
}
