package com.synci.app;

import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.function.Consumer;

/** Relay-side chunk reassembly with whole-blob hash verification and resume manifests. */
public final class MediaAssembler {
    public static final int MAX_CHUNK_BYTES = 256 * 1024;
    public static final int MAX_CHUNKS = 256; // 64 MiB raised ingest ceiling
    public static final int MAX_BLOB_BYTES = MAX_CHUNK_BYTES * MAX_CHUNKS;

    public static final class StoredBlob {
        public final String blobId;
        public final String kind;
        public final String name;
        public final double seconds;
        public final String sha256;
        public final byte[] sealed;
        StoredBlob(String blobId, String kind, String name, double seconds, String sha256, byte[] sealed) {
            this.blobId = blobId; this.kind = kind; this.name = name;
            this.seconds = seconds; this.sha256 = sha256; this.sealed = sealed;
        }
    }

    public interface Sink {
        void store(StoredBlob blob) throws Exception;
    }

    public static final class Ack {
        public final String blobId;
        public final int seq;
        public final boolean ok;
        public final String reason;
        public final boolean complete;
        public final boolean duplicate;
        public final boolean sync;
        public final int[] have;
        Ack(String blobId, int seq, boolean ok, String reason, boolean complete, boolean duplicate, boolean sync, int[] have) {
            this.blobId = blobId; this.seq = seq; this.ok = ok; this.reason = reason;
            this.complete = complete; this.duplicate = duplicate; this.sync = sync; this.have = have;
        }
    }

    private static final class State {
        int total;
        String sha256;
        String kind;
        String name;
        double seconds;
        TreeMap<Integer, byte[]> chunks = new TreeMap<>();
        TreeSet<Integer> have = new TreeSet<>();
        boolean complete;
        byte[] sealed;
    }

    private final Map<String, State> blobs = new HashMap<>();
    private final Consumer<String> onLog;
    private final Sink sink;
    private int oversizeCount = 0;
    private int corruptCount = 0;
    private int ingestEvents = 0;
    private int duplicateChunks = 0;

    public MediaAssembler(Consumer<String> onLog, Sink sink) {
        this.onLog = onLog == null ? s -> {} : onLog;
        this.sink = sink == null ? b -> {} : sink;
    }

    public synchronized int oversizeCount() { return oversizeCount; }
    public synchronized int corruptCount() { return corruptCount; }
    public synchronized int ingestEvents() { return ingestEvents; }
    public synchronized int duplicateChunks() { return duplicateChunks; }
    public synchronized int inFlightBlobs() {
        int n = 0;
        for (State st : blobs.values()) if (!st.complete) n++;
        return n;
    }

    private void log(String line) {
        ingestEvents++;
        try { onLog.accept(line); } catch (Exception ignored) {}
    }

    private Ack reject(String blobId, int seq, String reason) {
        return new Ack(blobId, seq, false, reason, false, false, false, new int[0]);
    }

    private int[] haveOf(State st) {
        int[] a = new int[st.have.size()];
        int i = 0;
        for (int v : st.have) a[i++] = v;
        return a;
    }

    public synchronized Ack accept(String blobId, int total, int seq, String sha256, String chunkSha256,
                                   String kind, String name, double seconds, String b64) {
        if (blobId == null || blobId.isEmpty() || blobId.length() > 128) return reject(String.valueOf(blobId), seq, "bad blobId");
        if (total < 1 || total > MAX_CHUNKS) {
            oversizeCount++;
            log("ingest oversize blob=" + blobId + " total=" + total + " maxChunks=" + MAX_CHUNKS + " count=" + oversizeCount);
            return reject(blobId, seq, "oversize");
        }
        if (seq < 0 || seq >= total) return reject(blobId, seq, "bad seq");
        byte[] chunk;
        try { chunk = Base64.getDecoder().decode(b64 == null ? "" : b64); }
        catch (Exception e) { return reject(blobId, seq, "corrupt"); }
        if (chunk.length == 0 || chunk.length > MAX_CHUNK_BYTES) {
            oversizeCount++;
            log("ingest oversize chunk=" + chunk.length + " max=" + MAX_CHUNK_BYTES + " count=" + oversizeCount);
            return reject(blobId, seq, "oversize");
        }
        String actualChunkHash = sha256Hex(chunk);
        if (!actualChunkHash.equals(chunkSha256 == null ? "" : chunkSha256)) {
            corruptCount++;
            log("media corrupt chunk blob=" + blobId + " seq=" + seq);
            return reject(blobId, seq, "corrupt");
        }
        State st = blobs.get(blobId);
        if (st == null) {
            st = new State();
            st.total = total;
            st.sha256 = sha256 == null ? "" : sha256;
            st.kind = kind == null ? "file" : kind;
            st.name = name == null ? "" : name;
            st.seconds = seconds;
            blobs.put(blobId, st);
        }
        if (st.total != total || !st.sha256.equals(sha256 == null ? "" : sha256)) {
            return reject(blobId, seq, "mismatch");
        }
        if (st.complete) {
            return new Ack(blobId, seq, true, "", true, true, false, haveOf(st));
        }
        if (st.chunks.containsKey(seq)) {
            if (!Arrays.equals(st.chunks.get(seq), chunk)) {
                corruptCount++;
                log("media conflicting duplicate blob=" + blobId + " seq=" + seq);
                return reject(blobId, seq, "corrupt");
            }
            duplicateChunks++;
            return new Ack(blobId, seq, true, "", false, true, false, haveOf(st));
        }
        st.chunks.put(seq, chunk);
        st.have.add(seq);
        boolean complete = false;
        if (st.chunks.size() == st.total) {
            java.io.ByteArrayOutputStream whole = new java.io.ByteArrayOutputStream();
            for (int i = 0; i < st.total; i++) {
                byte[] c = st.chunks.get(i);
                if (c == null) { whole = null; break; }
                whole.write(c, 0, c.length);
            }
            byte[] all = whole == null ? new byte[0] : whole.toByteArray();
            String actualWhole = sha256Hex(all);
            if (!actualWhole.equals(st.sha256)) {
                corruptCount++;
                log("media hash mismatch blob=" + blobId + " expected=" + st.sha256 + " actual=" + actualWhole);
                // Drop the just-accepted chunk so the sender can retry it; never store.
                st.chunks.remove(seq);
                st.have.remove(seq);
                return new Ack(blobId, seq, false, "hashMismatch", false, false, false, haveOf(st));
            }
            st.complete = true;
            st.sealed = all;
            st.chunks.clear();
            try {
                sink.store(new StoredBlob(blobId, st.kind, st.name, st.seconds, st.sha256, all));
            } catch (Exception e) {
                st.complete = false;
                st.sealed = null;
                st.chunks.clear();
                st.have.clear();
                log("media store failed blob=" + blobId + " reason=" + e.getMessage());
                return reject(blobId, seq, "storeFailed");
            }
            complete = true;
        }
        return new Ack(blobId, seq, true, "", complete, false, false, haveOf(st));
    }

    public synchronized Ack sync(String blobId, int total, String sha256) {
        State st = blobs.get(String.valueOf(blobId));
        if (st == null) {
            return new Ack(String.valueOf(blobId), -1, true, "", false, false, true, new int[0]);
        }
        if (st.total != total || !st.sha256.equals(sha256 == null ? "" : sha256)) {
            return new Ack(String.valueOf(blobId), -1, false, "mismatch", false, false, true, new int[0]);
        }
        return new Ack(String.valueOf(blobId), -1, true, "", st.complete, false, true, haveOf(st));
    }

    private static String sha256Hex(byte[] data) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(data);
            StringBuilder sb = new StringBuilder(d.length * 2);
            for (byte b : d) sb.append(String.format("%02x", b & 0xff));
            return sb.toString();
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }
}
