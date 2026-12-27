package com.you.life360monitor

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.util.Base64

class RuntimeLogicTest {
    private class MemKV : RelayKV {
        val map = HashMap<String, String>()
        override fun getString(key: String): String? = map[key]
        override fun putStringNow(key: String, value: String) { map[key] = value }
    }

    private fun tempDir(): File = Files.createTempDirectory("l360-test").toFile()

    private fun wav(data: ByteArray = ByteArray(640) { (it % 31).toByte() }): ByteArray {
        val head = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            .put("RIFF".toByteArray()).putInt(36 + data.size)
            .put("WAVE".toByteArray()).put("fmt ".toByteArray()).putInt(16)
            .putShort(1.toShort()).putShort(1.toShort()).putInt(16000).putInt(32000).putShort(2.toShort()).putShort(16)
            .put("data".toByteArray()).putInt(data.size).array()
        return head + data
    }

    private fun headerOnlyWav(claimed: Int): ByteArray {
        val head = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            .put("RIFF".toByteArray()).putInt(36 + claimed)
            .put("WAVE".toByteArray()).put("fmt ".toByteArray()).putInt(16)
            .putShort(1.toShort()).putShort(1.toShort()).putInt(16000).putInt(32000).putShort(2.toShort()).putShort(16)
            .put("data".toByteArray()).putInt(claimed).array()
        return head
    }

    private fun jpeg(): ByteArray = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 1, 2, 0xFF.toByte(), 0xD9.toByte())

    @Test fun savePolicyRoutesExportsPicturesAndWav() {
        assertEquals("exports", SavePolicy.folderFor("application/json", "pics"))
        assertEquals("exports", SavePolicy.folderFor("application/json"))
        assertEquals("exports", SavePolicy.folderFor("text/plain", "clips"))
        assertEquals("pics", SavePolicy.folderFor("image/jpeg", "exports"))
        assertEquals("clips", SavePolicy.folderFor("audio/wav", "pics"))
        assertEquals("clips", SavePolicy.folderFor("audio/wav"))
        assertEquals("exports", SavePolicy.folderFor("application/octet-stream", "exports"))
        assertEquals("notes.txt", SavePolicy.safeName("../a/notes.txt", "fallback"))
    }

    @Test fun writeFilePersistsBytesAndPropagatesFailures() {
        val root = tempDir()
        val bytes = "{\"hello\":true}".toByteArray()
        val f = SavePolicy.writeFile(root, "exports", "../exports/data.json", bytes)
        assertTrue(f.isFile)
        assertEquals("data.json", f.name)
        assertArrayEquals(bytes, f.readBytes())
        assertEquals("exports", f.parentFile?.name)
        assertEquals(root.canonicalFile, f.parentFile?.parentFile?.canonicalFile)
        assertEquals("fallback.bin", SavePolicy.safeName("..", "fallback.bin"))

        val blocked = File(root, "blocked")
        blocked.writeText("not a directory")
        var failed = false
        try { SavePolicy.writeFile(blocked, "pics", "x.jpg", jpeg()) }
        catch (e: IOException) { failed = true }
        assertTrue(failed)
    }

    @Test fun validatesWavAndJpegFixtures() {
        val goodWav = wav()
        assertTrue(goodWav.size > 44)
        assertTrue(SavePolicy.isWav(goodWav))
        assertFalse(SavePolicy.isWav(ByteArray(0)))
        assertFalse(SavePolicy.isWav(headerOnlyWav(0)))
        assertFalse(SavePolicy.isWav(headerOnlyWav(640)))
        assertFalse(SavePolicy.isWav(goodWav.copyOf(goodWav.size - 100)))
        val bits24 = goodWav.copyOf()
        bits24[34] = 24
        bits24[35] = 0
        assertFalse(SavePolicy.isWav(bits24))
        val nonPcm = goodWav.copyOf()
        nonPcm[20] = 3
        assertFalse(SavePolicy.isWav(nonPcm))
        assertTrue(SavePolicy.isJpeg(jpeg()))
        assertFalse(SavePolicy.isJpeg(ByteArray(0)))
        assertFalse(SavePolicy.isJpeg(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte())))
        assertFalse(SavePolicy.isJpeg(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 1, 2, 3, 4)))
    }

    @Test fun clipCatalogReconstructsDeduplicatesAndRejectsInvalidFiles() {
        val dir = tempDir()
        val kv = MemKV()
        val a = File(dir, "a.wav").apply { writeBytes(wav()); setLastModified(100_000L) }
        val b = File(dir, "b.wav").apply { writeBytes(wav()); setLastModified(200_000L) }
        val c = File(dir, "c.wav").apply { writeBytes(wav()); setLastModified(400_000L) }
        File(dir, "bad.wav").writeBytes(headerOnlyWav(640))
        val stored = JSONArray()
            .put(JSONObject().put("type", "clip").put("name", "a.wav").put("at", 100_000L))
            .put(JSONObject().put("type", "clip").put("name", "a.wav").put("at", 999_999L))
            .put(JSONObject().put("type", "clip").put("name", "missing.wav").put("at", 500_000L))
            .put(JSONObject().put("type", "clip").put("name", "b.wav").put("at", 300_000L))
        kv.putStringNow("clips", stored.toString())
        val cat = ClipCatalog(dir, kv)
        cat.restore()
        assertEquals(listOf("c.wav", "b.wav", "a.wav"), cat.clips.map { it.optString("name") })
        cat.save()
        val again = ClipCatalog(dir, kv)
        again.restore()
        assertEquals(listOf("c.wav", "b.wav", "a.wav"), again.clips.map { it.optString("name") })
        assertNotNull(a); assertNotNull(b); assertNotNull(c)
        assertTrue(again.upsert(JSONObject().put("name", "new.wav").put("at", 800_000L)))
        assertFalse(again.upsert(JSONObject().put("name", "../escape.wav")))
        assertEquals("new.wav", again.clips.first().optString("name"))
    }

    @Test fun clipSweepRulesShareAgeAndCapEviction() {
        val settings = JSONObject().put("clipRetentionDays", 90).put("clipCapMB", 50)
        val now = 10_000_000_000L
        val cap = ClipSweepRules.capBytes(settings)
        val old = now - 91L * ClipSweepRules.DAY_MS
        val plan = ClipSweepRules.plan(listOf(
            ClipSweepFile("old.wav", 10L, old),
            ClipSweepFile("a.wav", cap / 2, now - 20_000L),
            ClipSweepFile("b.wav", cap / 2 + 10L, now - 10_000L)
        ), settings, now)
        assertEquals(listOf("old.wav", "a.wav"), plan)
        assertFalse(plan.contains("b.wav"))
    }

    @Test fun clipCatalogSkipsOversizeFileBeforeReading() {
        val dir = tempDir()
        val kv = MemKV()
        val huge = File(dir, "huge.wav")
        java.io.RandomAccessFile(huge, "rw").use { it.setLength(SavePolicy.MAX_WAV_BYTES.toLong() + 1L) }
        val cat = ClipCatalog(dir, kv)
        cat.restore()
        assertTrue(cat.clips.isEmpty())
    }

    @Test fun seenStorePersistsDuplicatesAcrossRestart() {
        val kv = MemKV()
        val s = SeenIdStore(kv, limit = 3)
        assertTrue(s.firstSeen("a"))
        assertFalse(s.firstSeen("a"))
        assertTrue(s.firstSeen("b"))
        assertTrue(s.firstSeen("c"))
        assertTrue(s.firstSeen("d"))
        s.save()
        val restored = SeenIdStore(kv, limit = 3)
        restored.restore()
        assertEquals(listOf("b", "c", "d"), restored.ids.toList())
        assertFalse(restored.firstSeen("c"))
        assertFalse(restored.firstSeen("d"))
        assertTrue(restored.firstSeen("a"))
        restored.save()
        val again = SeenIdStore(kv, limit = 3)
        again.restore()
        assertEquals(listOf("c", "d", "a"), again.ids.toList())
    }

    @Test fun metaStoreRestoresPhotoKeysHistoryAlertsAndHealth() {
        val kv = MemKV()
        val jpegB64 = Base64.getEncoder().encodeToString(jpeg())
        val m = RelayMetaStore(kv)
        m.photo = jpegB64
        m.gps = JSONObject().put("type", "gps").put("lat", 12.5).put("lng", -7.25)
        m.keys.addLast("new-key"); m.keys.addLast("old-key")
        m.hist.addLast(JSONObject().put("type", "loc").put("t", 1000).put("lat", 1.0))
        m.alerts.addFirst(JSONObject().put("type", "alert").put("title", "Camera"))
        m.health.put("camera", "")
        m.save()
        val r = RelayMetaStore(kv)
        r.restore()
        assertEquals(jpegB64, r.photo)
        assertEquals(12.5, r.gps!!.optDouble("lat"), 0.0001)
        assertEquals(listOf("new-key", "old-key"), r.keys.toList())
        assertEquals(1, r.hist.size)
        assertEquals(1000, r.hist.first().optInt("t"))
        assertEquals("Camera", r.alerts.first().optString("title"))
        assertEquals("", r.health.optString("camera"))
    }

    @Test fun relayLifecycleReachesReadyWithoutAnyWebView() {
        val lc = RelayLifecycle()
        assertFalse("not ready before service starts", lc.ready())
        lc.onServiceCreated()
        assertFalse("not ready before relay listener binds", lc.ready())
        lc.onServerStarted()
        assertTrue("relay reaches ready without a WebView", lc.ready())
        assertFalse("ready does not require a WebView", lc.webViewAttachedNow())
        assertTrue("foreground service is active", lc.serviceActiveNow())
        lc.onWebViewAttached()
        lc.onWebViewDetached()
        assertTrue("WebView attach/detach cycles do not flap readiness", lc.ready())
    }

    @Test fun relayLifecycleSurvivesActivityStopAndDestroy() {
        val lc = RelayLifecycle()
        lc.onServiceCreated()
        lc.onServerStarted()
        lc.onWebViewAttached()
        lc.onActivityStopped()
        assertTrue("relay stays ready after activity onStop", lc.ready())
        assertTrue("foreground service survives activity stop", lc.serviceActiveNow())
        lc.onWebViewDetached()
        lc.onActivityDestroyed()
        assertTrue("relay stays ready after activity/WebView destruction", lc.ready())
        assertEquals(2, lc.activityStopsCount())
        lc.onServiceDestroyed()
        assertFalse("only service destruction clears readiness", lc.ready())
    }

    @Test fun relayMetaPersistsKeyIdsCaptureTimesAndSessions() {
        val kv = MemKV()
        val m = RelayMetaStore(kv)
        m.keys.addAll(listOf("newest ordinary", "older password"))
        m.keyIds.addAll(listOf("kid-2", "kid-1"))
        m.keyAts.addAll(listOf(2000L, 1000L))
        m.keySessions.addAll(listOf("s2", "s1"))
        m.save()
        val r = RelayMetaStore(kv)
        r.restore()
        assertEquals(listOf("newest ordinary", "older password"), r.keys.toList())
        assertEquals(listOf("kid-2", "kid-1"), r.keyIds.toList())
        assertEquals(listOf(2000L, 1000L), r.keyAts.toList())
        assertEquals(listOf("s2", "s1"), r.keySessions.toList())
        val legacy = MemKV()
        legacy.putStringNow("meta", JSONObject().put("keys", JSONArray().put("first").put("first")).toString())
        val repaired = RelayMetaStore(legacy)
        repaired.restore()
        assertEquals(2, repaired.keys.size)
        assertEquals(2, repaired.keyIds.size)
        assertEquals(2, repaired.keyIds.toSet().size)
        assertEquals(2, repaired.keyAts.size)
        assertEquals(2, repaired.keySessions.size)
    }

    @Test fun updateBannerLogsInstalledOfferedAndComparison() {
        val newer = updateBannerText(installed = 209, offered = 211)
        assertTrue(newer.contains("installed 209"))
        assertTrue(newer.contains("offered 211"))
        assertTrue(newer.contains("comparison offered > installed"))
        assertTrue(updateBannerText(211, 211).contains("comparison offered == installed"))
        assertTrue(updateBannerText(211, 209).contains("comparison offered < installed"))
    }

    @Test fun callAudioCoreReconcilesDuplicateEventsAndRecordOffIsInert() {
        val off = CallAudioCore()
        val offStart = off.event("ck-off", "+15550100", "outgoing", "start", 100.0, false)
        val offDup = off.event("tel-off", "+15550100", "outgoing", "start", 101.0, false)
        val offEnd = off.event("ck-off", "+15550100", "outgoing", "end", 110.0, false)
        assertEquals("", offStart.action)
        assertTrue(offDup.duplicate)
        assertEquals("", offEnd.action)
        val on = CallAudioCore()
        val s1 = on.event("ck-1", "+15550101", "outgoing", "start", 200.0, true)
        val s2 = on.event("tel-1", "+15550101", "outgoing", "start", 201.0, true)
        val e1 = on.event("ck-1", "+15550101", "outgoing", "end", 320.0, true)
        val e2 = on.event("tel-1", "+15550101", "outgoing", "end", 321.0, true)
        val e3 = on.event("tel-1", "+15550101", "outgoing", "end", 322.0, true)
        assertEquals("start", s1.action)
        assertEquals("call-1", s1.session)
        assertTrue(s2.duplicate)
        assertEquals("", e1.action)
        assertEquals("stop", e2.action)
        assertEquals(121.0, e2.seconds, 0.001)
        assertEquals("", e3.action)
        assertTrue(AudioStateTrace.format("route-change", "outputs=Speaker", 1234500.0, "bg").contains("ts=1234.500"))
        assertTrue(AudioStateTrace.format("route-change", "outputs=Speaker", 1234500.0, "bg").contains("thread=bg"))
    }

    @Test fun clipPlaybackParserAcceptsPcm16WavAndRejectsInvalid() {
        val parsed = ClipPlaybackCore.parsePcm16Wav(wav(ByteArray(320) { 0 }))
        assertNotNull(parsed)
        assertEquals(16000, parsed!!.sampleRate)
        assertEquals(1, parsed.channels)
        assertEquals(320, parsed.pcm.size)
        assertNull(ClipPlaybackCore.parsePcm16Wav(ByteArray(10)))
        assertNull(ClipPlaybackCore.parsePcm16Wav(headerOnlyWav(640)))
    }

    @Test fun counterCommitCoalescesFiftyFramesIntoOneCommit() {
        val tasks = mutableListOf<Runnable>()
        var commits = 0
        val core = CounterCommitCore({ task -> tasks.add(task) }, { commits++ })
        repeat(50) { core.mark() }
        assertEquals(1, tasks.size)
        assertEquals(0, commits)
        tasks.removeAt(0).run()
        assertEquals(1, commits)
        core.mark()
        core.mark()
        assertEquals(1, tasks.size)
        tasks.removeAt(0).run()
        assertEquals(2, commits)
    }

    @Test fun retryPolicyBacksOffAndCaps() {
        val p = RetryPolicy(5_000L, 60_000L)
        assertEquals(5_000L, p.delayMs(0))
        assertEquals(10_000L, p.delayMs(1))
        assertEquals(20_000L, p.delayMs(2))
        assertEquals(40_000L, p.delayMs(3))
        assertEquals(60_000L, p.delayMs(4))
        assertEquals(60_000L, p.delayMs(99))
        assertEquals(5_000L, p.delayMs(-3))
    }

    @Test fun cryptoAndRelayCryptoDir0Interchangeable() {
        val n = 1L
        val fromRelay = RelayCrypto.seal("crypto-drift", 0, n)!!
        assertEquals("crypto-drift", Crypto.open(fromRelay))
        val fromCrypto = Crypto.seal("crypto-drift", 0)!!
        assertEquals("crypto-drift", RelayCrypto.open(fromCrypto))
    }

    @Test fun pendingBinEvictsOldestVideoBeforePcm() {
        val q = ArrayDeque<ByteArray>()
        for (i in 0 until 200) q.addLast(byteArrayOf(0x01, i.toByte()))
        q.addLast(byteArrayOf(0x00, 1, 2, 3))
        PendingBinCore.evict(q, 200)
        assertEquals(200, q.size)
        assertTrue(q.any { it.isNotEmpty() && it[0].toInt() == 0x00 })
        assertEquals(0x01.toByte(), q.first()[1])
        val pcmOnly = ArrayDeque<ByteArray>()
        for (i in 0 until 205) pcmOnly.addLast(byteArrayOf(0x00, i.toByte()))
        PendingBinCore.evict(pcmOnly, 200)
        assertEquals(205, pcmOnly.size)
    }

}
