package com.synci.app;

import org.junit.Test;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;

import static org.junit.Assert.*;

public class MediaAssemblerTest {
    private static String sha(byte[] b) throws Exception {
        byte[] d = MessageDigest.getInstance("SHA-256").digest(b);
        StringBuilder sb = new StringBuilder();
        for (byte x : d) sb.append(String.format("%02x", x & 0xff));
        return sb.toString();
    }

    private static byte[] sample(int n) {
        byte[] b = new byte[n];
        for (int i = 0; i < n; i++) b[i] = (byte) ((i * 31 + 7) % 251);
        return b;
    }

    private static MediaAssembler.Ack accept(MediaAssembler a, String blobId, byte[] whole, int seq, int total,
                                             String wholeSha, byte[] chunk, String kind, String name) throws Exception {
        return a.accept(blobId, total, seq, wholeSha, sha(chunk), kind, name, 0,
                Base64.getEncoder().encodeToString(chunk));
    }

    @Test public void lostChunkRetriesThenCompletesAndWholeHashVerified() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(700 * 1024);
        String h = sha(whole);
        int total = 3;
        MediaAssembler.Ack a0 = accept(a, "lost", whole, 0, total, h, java.util.Arrays.copyOfRange(whole, 0, 256 * 1024), "clip", "a.wav");
        assertTrue(a0.ok);
        assertFalse(a0.complete);
        // seq 1 lost -> send seq 2 out of order
        MediaAssembler.Ack a2 = accept(a, "lost", whole, 2, total, h, java.util.Arrays.copyOfRange(whole, 512 * 1024, whole.length), "clip", "a.wav");
        assertTrue(a2.ok);
        assertFalse(a2.complete);
        assertEquals(2, a2.have.length);
        assertEquals(0, stored.size());
        MediaAssembler.Ack a1 = accept(a, "lost", whole, 1, total, h, java.util.Arrays.copyOfRange(whole, 256 * 1024, 512 * 1024), "clip", "a.wav");
        assertTrue(a1.ok && a1.complete);
        assertEquals(1, stored.size());
        assertArrayEquals(whole, stored.get(0).sealed);
        assertEquals(h, stored.get(0).sha256);
    }

    @Test public void corruptedChunkRejectedThenGoodRetryRecovers() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(600 * 1024);
        String h = sha(whole);
        byte[] c0 = java.util.Arrays.copyOfRange(whole, 0, 256 * 1024);
        byte[] bad = c0.clone();
        bad[0] ^= 1;
        MediaAssembler.Ack rejected = a.accept("corrupt", 3, 0, h, sha(c0), "clip", "c.wav", 0,
                Base64.getEncoder().encodeToString(bad));
        assertFalse(rejected.ok);
        assertEquals("corrupt", rejected.reason);
        assertEquals(1, a.corruptCount());
        assertEquals(0, stored.size());
        assertTrue(accept(a, "corrupt", whole, 0, 3, h, c0, "clip", "c.wav").ok);
        assertTrue(accept(a, "corrupt", whole, 1, 3, h, java.util.Arrays.copyOfRange(whole, 256 * 1024, 512 * 1024), "clip", "c.wav").ok);
        MediaAssembler.Ack last = accept(a, "corrupt", whole, 2, 3, h, java.util.Arrays.copyOfRange(whole, 512 * 1024, whole.length), "clip", "c.wav");
        assertTrue(last.ok && last.complete);
        assertEquals(1, stored.size());
        assertArrayEquals(whole, stored.get(0).sealed);
    }

    @Test public void duplicatedChunkIsIdempotentAndStoresOnce() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(600 * 1024);
        String h = sha(whole);
        byte[] c0 = java.util.Arrays.copyOfRange(whole, 0, 256 * 1024);
        MediaAssembler.Ack first = a.accept("dup", 3, 0, h, sha(c0), "clip", "d.wav", 0, Base64.getEncoder().encodeToString(c0));
        MediaAssembler.Ack second = a.accept("dup", 3, 0, h, sha(c0), "clip", "d.wav", 0, Base64.getEncoder().encodeToString(c0));
        assertTrue(first.ok && second.ok && second.duplicate);
        assertTrue(accept(a, "dup", whole, 1, 3, h, java.util.Arrays.copyOfRange(whole, 256 * 1024, 512 * 1024), "clip", "d.wav").ok);
        MediaAssembler.Ack last = accept(a, "dup", whole, 2, 3, h, java.util.Arrays.copyOfRange(whole, 512 * 1024, whole.length), "clip", "d.wav");
        assertTrue(last.complete);
        // Duplicate final after completion returns complete without storing twice.
        MediaAssembler.Ack again = accept(a, "dup", whole, 2, 3, h, java.util.Arrays.copyOfRange(whole, 512 * 1024, whole.length), "clip", "d.wav");
        assertTrue(again.ok && again.complete);
        assertEquals(1, stored.size());
    }

    @Test public void resumeManifestsAndRelayRestart() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(700 * 1024);
        String h = sha(whole);
        MediaAssembler.Ack sync0 = a.sync("resume", 3, h);
        assertTrue(sync0.ok && sync0.sync && sync0.have.length == 0 && !sync0.complete);
        assertTrue(accept(a, "resume", whole, 0, 3, h, java.util.Arrays.copyOfRange(whole, 0, 256 * 1024), "clip", "r.wav").ok);
        assertTrue(accept(a, "resume", whole, 1, 3, h, java.util.Arrays.copyOfRange(whole, 256 * 1024, 512 * 1024), "clip", "r.wav").ok);
        MediaAssembler.Ack sync1 = a.sync("resume", 3, h);
        assertEquals(2, sync1.have.length);
        assertFalse(sync1.complete);
        // Relay restarts with fresh in-memory assembler; sender sees empty have and resends all.
        MediaAssembler restarted = new MediaAssembler(null, stored::add);
        MediaAssembler.Ack sync2 = restarted.sync("resume", 3, h);
        assertEquals(0, sync2.have.length);
        assertTrue(accept(restarted, "resume", whole, 0, 3, h, java.util.Arrays.copyOfRange(whole, 0, 256 * 1024), "clip", "r.wav").ok);
        assertTrue(accept(restarted, "resume", whole, 1, 3, h, java.util.Arrays.copyOfRange(whole, 256 * 1024, 512 * 1024), "clip", "r.wav").ok);
        MediaAssembler.Ack last = accept(restarted, "resume", whole, 2, 3, h, java.util.Arrays.copyOfRange(whole, 512 * 1024, whole.length), "clip", "r.wav");
        assertTrue(last.complete);
        assertArrayEquals(whole, stored.get(0).sealed);
    }

    @Test public void hashMismatchRejectedBeforeStorage() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(300 * 1024);
        String fake = "0".repeat(64);
        MediaAssembler.Ack a0 = accept(a, "badhash", whole, 0, 2, fake, java.util.Arrays.copyOfRange(whole, 0, 256 * 1024), "clip", "x.wav");
        assertTrue(a0.ok);
        MediaAssembler.Ack a1 = accept(a, "badhash", whole, 1, 2, fake, java.util.Arrays.copyOfRange(whole, 256 * 1024, whole.length), "clip", "x.wav");
        assertFalse(a1.ok);
        assertEquals("hashMismatch", a1.reason);
        assertTrue(stored.isEmpty());
    }

    @Test public void ingestCeilingIncrementsCounterAndLogs() {
        List<String> logs = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(logs::add, b -> {});
        MediaAssembler.Ack tooMany = a.accept("too-many", 9999, 0, "x", "x", "clip", "x.wav", 0, "AA==");
        assertFalse(tooMany.ok);
        assertEquals("oversize", tooMany.reason);
        byte[] big = new byte[MediaAssembler.MAX_CHUNK_BYTES + 1];
        MediaAssembler.Ack tooBig = a.accept("too-big", 1, 0, "x", "x", "clip", "x.wav", 0, Base64.getEncoder().encodeToString(big));
        assertFalse(tooBig.ok);
        assertEquals("oversize", tooBig.reason);
        assertEquals(2, a.oversizeCount());
        assertTrue(logs.stream().anyMatch(l -> l.contains("ingest oversize")));
        assertTrue(logs.stream().anyMatch(l -> l.contains("count=2")));
    }

    @Test public void fiveMegabyteBlobCompletesWithLossAndDuplicate() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(5 * 1024 * 1024);
        String h = sha(whole);
        int total = (whole.length + MediaAssembler.MAX_CHUNK_BYTES - 1) / MediaAssembler.MAX_CHUNK_BYTES;
        assertEquals(20, total);
        for (int i = 0; i < total; i++) {
            int start = i * MediaAssembler.MAX_CHUNK_BYTES;
            int end = Math.min(whole.length, start + MediaAssembler.MAX_CHUNK_BYTES);
            byte[] chunk = java.util.Arrays.copyOfRange(whole, start, end);
            MediaAssembler.Ack ack = accept(a, "five-mb", whole, i, total, h, chunk, "file", "big.bin");
            assertTrue(ack.ok);
            if (i == 7) {
                MediaAssembler.Ack dup = accept(a, "five-mb", whole, i, total, h, chunk, "file", "big.bin");
                assertTrue(dup.duplicate);
            }
            if (i == total - 1) assertTrue(ack.complete);
            else assertFalse(ack.complete);
        }
        assertEquals(1, stored.size());
        assertEquals(5 * 1024 * 1024, stored.get(0).sealed.length);
        assertArrayEquals(whole, stored.get(0).sealed);
    }

    @Test public void outOfOrderSeq3Before2WaitsThenCompletes() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(1536 * 1024);
        String h = sha(whole);
        int total = (whole.length + MediaAssembler.MAX_CHUNK_BYTES - 1) / MediaAssembler.MAX_CHUNK_BYTES;
        assertTrue("expected 5+ chunks, got " + total, total >= 5);
        int[] order = {0, 1, 3};
        for (int seq : order) {
            byte[] chunk = java.util.Arrays.copyOfRange(whole, seq * MediaAssembler.MAX_CHUNK_BYTES,
                    Math.min(whole.length, (seq + 1) * MediaAssembler.MAX_CHUNK_BYTES));
            assertTrue(accept(a, "ooo", whole, seq, total, h, chunk, "file", "ooo.bin").ok);
        }
        MediaAssembler.Ack syncAfter3 = a.sync("ooo", total, h);
        assertTrue(syncAfter3.ok && !syncAfter3.complete);
        assertTrue(java.util.Arrays.stream(syncAfter3.have).anyMatch(x -> x == 3));
        assertFalse(java.util.Arrays.stream(syncAfter3.have).anyMatch(x -> x == 2));
        assertTrue("stored before missing seq 2 arrived", stored.isEmpty());
        for (int seq = 4; seq < total; seq++) {
            byte[] chunk = java.util.Arrays.copyOfRange(whole, seq * MediaAssembler.MAX_CHUNK_BYTES,
                    Math.min(whole.length, (seq + 1) * MediaAssembler.MAX_CHUNK_BYTES));
            MediaAssembler.Ack ack = accept(a, "ooo", whole, seq, total, h, chunk, "file", "ooo.bin");
            assertTrue(ack.ok && !ack.complete);
        }
        assertTrue("stored before missing seq 2 arrived", stored.isEmpty());
        byte[] c2 = java.util.Arrays.copyOfRange(whole, 2 * MediaAssembler.MAX_CHUNK_BYTES, 3 * MediaAssembler.MAX_CHUNK_BYTES);
        MediaAssembler.Ack last = accept(a, "ooo", whole, 2, total, h, c2, "file", "ooo.bin");
        assertTrue(last.ok && last.complete);
        assertEquals(1, stored.size());
        assertArrayEquals(whole, stored.get(0).sealed);
    }

    @Test public void finalChunkWholeBlobHashMismatchRejectedThenRetryStores() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(1536 * 1024);
        String h = sha(whole);
        int total = (whole.length + MediaAssembler.MAX_CHUNK_BYTES - 1) / MediaAssembler.MAX_CHUNK_BYTES;
        assertTrue(total >= 5);
        for (int seq = 0; seq < total - 1; seq++) {
            byte[] chunk = java.util.Arrays.copyOfRange(whole, seq * MediaAssembler.MAX_CHUNK_BYTES,
                    (seq + 1) * MediaAssembler.MAX_CHUNK_BYTES);
            assertTrue(accept(a, "finalhash", whole, seq, total, h, chunk, "file", "final.bin").ok);
        }
        int finalSeq = total - 1;
        int start = finalSeq * MediaAssembler.MAX_CHUNK_BYTES;
        byte[] goodFinal = java.util.Arrays.copyOfRange(whole, start, whole.length);
        byte[] badFinal = goodFinal.clone();
        badFinal[0] ^= 0x55;
        // Valid per-chunk SHA so the final chunk reaches whole-blob SHA verification.
        MediaAssembler.Ack bad = a.accept("finalhash", total, finalSeq, h, sha(badFinal),
                "file", "final.bin", 0, Base64.getEncoder().encodeToString(badFinal));
        assertFalse(bad.ok);
        assertEquals("hashMismatch", bad.reason);
        assertTrue("blob stored despite hashMismatch", stored.isEmpty());
        MediaAssembler.Ack afterBad = a.sync("finalhash", total, h);
        assertFalse(afterBad.complete);
        assertFalse(java.util.Arrays.stream(afterBad.have).anyMatch(x -> x == finalSeq));
        MediaAssembler.Ack good = accept(a, "finalhash", whole, finalSeq, total, h, goodFinal, "file", "final.bin");
        assertTrue(good.ok && good.complete);
        assertEquals(1, stored.size());
        assertArrayEquals(whole, stored.get(0).sealed);
        assertEquals(h, stored.get(0).sha256);
    }

    @Test public void middleChunkCorruptionDuplicateAndDropRecover() throws Exception {
        List<MediaAssembler.StoredBlob> stored = new ArrayList<>();
        MediaAssembler a = new MediaAssembler(null, stored::add);
        byte[] whole = sample(1536 * 1024);
        String h = sha(whole);
        int total = (whole.length + MediaAssembler.MAX_CHUNK_BYTES - 1) / MediaAssembler.MAX_CHUNK_BYTES;
        assertTrue(total >= 5);
        int mid = total / 2;
        assertTrue(mid > 0 && mid < total - 1);
        byte[] midChunk = java.util.Arrays.copyOfRange(whole, mid * MediaAssembler.MAX_CHUNK_BYTES,
                (mid + 1) * MediaAssembler.MAX_CHUNK_BYTES);
        byte[] corrupt = midChunk.clone();
        corrupt[0] ^= 0xff;
        MediaAssembler.Ack bad = a.accept("mid", total, mid, h, sha(midChunk), "file", "mid.bin", 0,
                Base64.getEncoder().encodeToString(corrupt));
        assertFalse(bad.ok);
        assertEquals("corrupt", bad.reason);
        for (int seq = 0; seq < total; seq++) {
            if (seq == mid) continue;
            byte[] chunk = java.util.Arrays.copyOfRange(whole, seq * MediaAssembler.MAX_CHUNK_BYTES,
                    Math.min(whole.length, (seq + 1) * MediaAssembler.MAX_CHUNK_BYTES));
            assertTrue(accept(a, "mid", whole, seq, total, h, chunk, "file", "mid.bin").ok);
        }
        MediaAssembler.Ack first = accept(a, "mid", whole, mid, total, h, midChunk, "file", "mid.bin");
        assertTrue(first.ok && first.complete);
        MediaAssembler.Ack dup = accept(a, "mid", whole, mid, total, h, midChunk, "file", "mid.bin");
        assertTrue(dup.ok && dup.complete);
        assertEquals(1, stored.size());
        assertArrayEquals(whole, stored.get(0).sealed);
    }
}
