package com.synci.app;

import org.json.JSONObject;
import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

import static org.junit.Assert.*;

public class WireCryptoTest {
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
        try {
            recvSeq.openMessage(f1, 0);
            fail("counter regression accepted");
        } catch (WireCrypto.CryptoException e) {
            assertEquals("counterRegression", e.reason);
        }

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
