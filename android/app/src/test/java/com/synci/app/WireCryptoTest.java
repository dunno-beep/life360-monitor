package com.synci.app;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Set;

import static org.junit.Assert.*;

public class WireCryptoTest {
    private static Path findWireConformanceFixture() throws Exception {
        Path dir = Paths.get("").toAbsolutePath();
        while (dir != null) {
            Path candidate = dir.resolve("tests/fixtures/wire-conformance.json");
            if (Files.isRegularFile(candidate)) return candidate;
            dir = dir.getParent();
        }
        throw new AssertionError("tests/fixtures/wire-conformance.json not found from " + Paths.get("").toAbsolutePath());
    }

    @Test public void sharedWireConformanceFixture() throws Exception {
        Path fixture = findWireConformanceFixture();
        String json = new String(Files.readAllBytes(fixture), StandardCharsets.UTF_8);
        JSONObject root = new JSONObject(json);
        JSONArray scenarios = root.getJSONArray("scenarios");
        assertTrue("wire conformance fixture must contain scenarios", scenarios.length() > 0);
        for (int s = 0; s < scenarios.length(); s++) {
            JSONObject scenario = scenarios.getJSONObject(s);
            String name = scenario.optString("name", "scenario-" + s);
            JSONArray steps = scenario.getJSONArray("steps");
            WireCrypto wire = new WireCrypto(Protocol.DEVICE_TOKEN);
            Set<String> seen = new HashSet<>();
            for (int i = 0; i < steps.length(); i++) {
                String label = "wire conformance " + name + " step " + (i + 1);
                JSONObject step = steps.getJSONObject(i);
                byte[] frame = WireCrypto.unbase64(step.getString("frame_b64"));
                int direction = step.getInt("direction");
                JSONObject expect = step.getJSONObject("expect");
                if (expect.getBoolean("ok")) {
                    boolean expectDuplicate = expect.getBoolean("duplicate");
                    boolean expectIdSeen = expect.getBoolean("idSeen");
                    long expectCounter = expect.getLong("counter");
                    try {
                        WireCrypto.OpenedMessage opened = wire.openMessageDetailed(frame, direction);
                        assertEquals(label + ": duplicate", expectDuplicate, opened.duplicate);
                        String id = opened.object.optString("id", "");
                        boolean idSeen = !id.isEmpty() && seen.contains(id);
                        assertEquals(label + ": idSeen", expectIdSeen, idSeen);
                        assertEquals(label + ": counter", expectCounter, wire.highWater(direction));
                        if (!opened.duplicate) {
                            wire.commitId(id);
                            if (!id.isEmpty()) seen.add(id);
                        }
                    } catch (WireCrypto.CryptoException e) {
                        fail(label + ": unexpected " + e.reason);
                    }
                } else {
                    String expectedError = expect.getString("error");
                    try {
                        wire.openMessageDetailed(frame, direction);
                        fail(label + ": expected " + expectedError + " but ok");
                    } catch (WireCrypto.CryptoException e) {
                        assertEquals(label + ": error", expectedError, e.reason);
                    }
                }
            }
        }
    }

    @Test public void roundTripAndTamperAndRegressionAndReplay() throws Exception {
        WireCrypto sender = new WireCrypto("unit-token");
        WireCrypto receiver = new WireCrypto("unit-token");
        JSONObject msg = new JSONObject().put("id", "m1").put("type", "diag").put("line", "hello");
        byte[] frame = sender.sealMessage(msg, 0);
        JSONObject opened = receiver.openMessage(frame, 0);
        assertEquals("m1", opened.getString("id"));
        assertEquals("hello", opened.getString("line"));
        assertEquals(12, WireCrypto.nonce(0, 1).length);
        assertEquals(0, WireCrypto.nonce(0, 1)[11]);
        assertEquals((byte) 0x80, WireCrypto.nonce(1, 1)[0]);

        byte[] tampered = frame.clone();
        tampered[tampered.length - 1] ^= 1;
        WireCrypto fresh = new WireCrypto("unit-token");
        try {
            fresh.openMessage(tampered, 0);
            fail("tampered frame accepted");
        } catch (WireCrypto.CryptoException e) {
            assertEquals("decryptFailed", e.reason);
        }
        // A tampered frame must not advance the high-water mark.
        assertEquals("m1", fresh.openMessage(frame, 0).getString("id"));

        WireCrypto seq = new WireCrypto("unit-token");
        WireCrypto recvSeq = new WireCrypto("unit-token");
        byte[] f1 = seq.sealMessage(new JSONObject().put("id", "r1"), 0);
        byte[] f2 = seq.sealMessage(new JSONObject().put("id", "r2"), 0);
        recvSeq.openMessage(f2, 0);
        JSONObject resynced = recvSeq.openMessage(f1, 0);
        assertEquals("r1", resynced.getString("id"));
        assertEquals(1, recvSeq.highWater(0));

        WireCrypto dupSend = new WireCrypto("unit-token");
        WireCrypto dupRecv = new WireCrypto("unit-token");
        byte[] d1 = dupSend.sealMessage(new JSONObject().put("id", "same"), 0);
        dupRecv.openMessage(d1, 0);
        byte[] d2 = dupSend.sealMessage(new JSONObject().put("id", "same").put("n", 2), 0);
        try {
            dupRecv.openMessage(d2, 0);
            fail("duplicate id accepted");
        } catch (WireCrypto.CryptoException e) {
            assertEquals("duplicateId", e.reason);
        }
        try {
            dupRecv.openMessage(d1, 0);
            fail("old replay accepted");
        } catch (WireCrypto.CryptoException e) {
            assertEquals("duplicateId", e.reason);
        }

        WireCrypto wrongDir = new WireCrypto("unit-token");
        try {
            wrongDir.openMessage(frame, 1);
            fail("wrong direction accepted");
        } catch (WireCrypto.CryptoException e) {
            assertEquals("badDirection", e.reason);
        }
    }

    @Test public void seenWindowRejectsReplayAfter300Frames() throws Exception {
        WireCrypto sender = new WireCrypto("unit-token");
        WireCrypto receiver = new WireCrypto("unit-token");
        byte[] first = sender.sealMessage(new JSONObject().put("id", "window-first"), 0);
        receiver.openMessage(first, 0);
        for (int i = 0; i < 300; i++) {
            byte[] f = sender.sealMessage(new JSONObject().put("id", "window-" + i), 0);
            receiver.openMessage(f, 0);
        }
        try {
            receiver.openMessage(first, 0);
            fail("first frame replay accepted after 300 frames");
        } catch (WireCrypto.CryptoException e) {
            assertEquals("duplicateId", e.reason);
        }
    }

    @Test public void wholeBlobSealedOnceAndCounterAdvancesOnce() throws Exception {
        WireCrypto sender = new WireCrypto("unit-token");
        WireCrypto receiver = new WireCrypto("unit-token");
        byte[] plain = new byte[600 * 1024];
        java.util.Arrays.fill(plain, (byte) 0x5a);
        byte[] sealed = sender.sealBlob(plain);
        assertArrayEquals(plain, receiver.openBlob(sealed));
        try { receiver.openBlob(sealed); fail("blob replay accepted"); }
        catch (WireCrypto.CryptoException e) { assertEquals("counterRegression", e.reason); }
        byte[] second = sender.sealBlob(new byte[]{1, 2, 3});
        assertArrayEquals(new byte[]{1, 2, 3}, receiver.openBlob(second));
        byte[] tampered = sealed.clone();
        tampered[tampered.length - 1] ^= 1;
        try { new WireCrypto("unit-token").openBlob(tampered); fail("tampered blob accepted"); }
        catch (WireCrypto.CryptoException e) { assertEquals("decryptFailed", e.reason); }
    }

    @Test public void clipMagicAndTag() throws Exception {
        WireCrypto sender = new WireCrypto("unit-token");
        WireCrypto receiver = new WireCrypto("unit-token");
        byte[] wav = "RIFF....WAVEdata".getBytes(StandardCharsets.US_ASCII);
        byte[] sealed = sender.sealClip(wav);
        assertEquals("S2CL", new String(Arrays.copyOfRange(sealed, 0, 4), StandardCharsets.US_ASCII));
        assertArrayEquals(wav, receiver.openClip(sealed));

        byte[] badMagic = sealed.clone();
        badMagic[0] = 0;
        try { receiver.openClip(badMagic); fail("bad magic accepted"); }
        catch (WireCrypto.CryptoException e) { assertEquals("badMagic", e.reason); }

        byte[] badTag = sealed.clone();
        badTag[badTag.length - 1] ^= 1;
        try { receiver.openClip(badTag); fail("bad tag accepted"); }
        catch (WireCrypto.CryptoException e) { assertEquals("decryptFailed", e.reason); }
    }
}
