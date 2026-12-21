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

    @Test fun relayMetaPersistsKeyIdsAndRepairsLegacyRows() {
        val kv = MemKV()
        val m = RelayMetaStore(kv)
        m.keys.addLast("newest ordinary")
        m.keys.addLast("older password")
        m.keyIds.addLast("kid-2")
        m.keyIds.addLast("kid-1")
        m.save()
        val restored = RelayMetaStore(kv)
        restored.restore()
        assertEquals(listOf("newest ordinary", "older password"), restored.keys.toList())
        assertEquals(listOf("kid-2", "kid-1"), restored.keyIds.toList())

        val legacy = MemKV()
        legacy.putStringNow("meta", JSONObject().put("keys", JSONArray().put("first").put("first")).toString())
        val repaired = RelayMetaStore(legacy)
        repaired.restore()
        assertEquals(2, repaired.keys.size)
        assertEquals(2, repaired.keyIds.size)
        assertEquals(2, repaired.keyIds.toSet().size)
        assertTrue(repaired.keyIds.all { it.isNotEmpty() })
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
    @Test fun parseChannelContract() {
        assertEquals(209, parseChannel("209"))
        assertEquals(209, parseChannel(" 209\n"))
        assertEquals(209, parseChannel("\uFEFF209"))
        assertEquals(209, parseChannel("209.0"))
        assertNull(parseChannel("build 209"))
        assertNull(parseChannel(""))
        assertNull(parseChannel(null))
        assertNull(parseChannel("<html>404</html>"))
        assertNull(parseChannel("-3"))
        assertEquals(999_999_999, parseChannel("999999999"))
        assertNull(parseChannel("1000000000"))
    }

    @Test fun updateAutomaticChecksOfferOnceAndRequireExplicitConfirmation() {
        var fetchCalls = 0
        var promptCalls = 0
        var promptRemote = 0
        var installCalls = 0
        val flow = UpdateFlow(
            currentBuild = 209,
            fetch = { fetchCalls++; 211 },
            prompt = { promptCalls++; promptRemote = it },
            install = { installCalls++ }
        )
        for (trigger in listOf(UpdateTrigger.LAUNCH, UpdateTrigger.RESUME, UpdateTrigger.TIMER, UpdateTrigger.BACKGROUND)) {
            flow.run(trigger)
        }
        assertEquals("automatic triggers fetch metadata", 4, fetchCalls)
        assertEquals("automatic triggers offer newer build once", 1, promptCalls)
        assertEquals(211, promptRemote)
        assertEquals("automatic triggers never silently install", 0, installCalls)
        assertEquals("automatic offer remembers pending build", 211, flow.pendingRemote)
        assertEquals(UpdateEffect.CHECK_METADATA, UpdatePolicy.effect(UpdateTrigger.LAUNCH))
        assertEquals(UpdateEffect.CHECK_METADATA, UpdatePolicy.effect(UpdateTrigger.RESUME))
        assertEquals(UpdateEffect.CHECK_METADATA, UpdatePolicy.effect(UpdateTrigger.TIMER))
        assertEquals(UpdateEffect.CHECK_METADATA, UpdatePolicy.effect(UpdateTrigger.BACKGROUND))
        assertEquals(UpdateEffect.CHECK_METADATA, UpdatePolicy.effect(UpdateTrigger.MANUAL_CHECK_TAP))
        assertEquals(UpdateEffect.NONE, UpdatePolicy.effect(UpdateTrigger.CONFIRMATION, approved = false))

        flow.run(UpdateTrigger.MANUAL_CHECK_TAP)
        assertEquals("manual check still fetches metadata", 5, fetchCalls)
        assertEquals("same offered build does not prompt-loop", 1, promptCalls)
        assertEquals("manual check does not install", 0, installCalls)
        assertEquals(211, flow.pendingRemote)

        flow.run(UpdateTrigger.CONFIRMATION, approved = false)
        assertEquals("declined confirmation does not install", 0, installCalls)
        assertEquals("declined confirmation clears pending", 0, flow.pendingRemote)
        flow.run(UpdateTrigger.CONFIRMATION, approved = true)
        assertEquals("approval after decline cannot install without new check", 0, installCalls)
        flow.run(UpdateTrigger.MANUAL_CHECK_TAP)
        flow.run(UpdateTrigger.CONFIRMATION, approved = true)
        assertEquals("approved confirmation installs once", 1, installCalls)
        assertEquals("approved confirmation consumes pending build", 0, flow.pendingRemote)
        flow.run(UpdateTrigger.CONFIRMATION, approved = true)
        assertEquals("second confirmation cannot reinstall without new approved check", 1, installCalls)

        var downPrompt = 0
        var downInstall = 0
        val down = UpdateFlow(211, fetch = { 209 }, prompt = { downPrompt++ }, install = { downInstall++ })
        down.run(UpdateTrigger.LAUNCH)
        down.run(UpdateTrigger.CONFIRMATION, approved = true)
        assertEquals("downgrade metadata never prompts", 0, downPrompt)
        assertEquals("downgrade never installs", 0, downInstall)
        assertEquals(0, down.pendingRemote)
    }

    @Test fun refreshCoreBuildsCorrelatedIdsAndRespectsLocationPermission() {
        assertEquals("r1", RefreshCore.requestId("  r1  "))
        assertEquals("", RefreshCore.requestId(null))
        assertEquals(100, RefreshCore.requestId("a".repeat(120)).length)
        assertEquals("r1:sync", RefreshCore.syncResponseId("r1"))
        assertEquals("sync", RefreshCore.syncResponseId(""))
        val snap = JSONObject().put("type", "snapshotRequest").put("id", " r1 ")
        assertEquals("r1", RefreshCore.snapshotRequestId(snap))
        val cmd = JSONObject().put("type", "cmd").put("cmd", "syncNow").put("id", " r1 ")
        assertNull(RefreshCore.snapshotRequestId(cmd))
        assertEquals("r1", RefreshCore.syncCommandId(cmd))
        assertNull(RefreshCore.syncCommandId(JSONObject().put("type", "cmd").put("cmd", "listen").put("id", "r1")))
        assertTrue(RefreshCore.shouldRequestFix(locationEnabled = true, authorized = true))
        assertFalse(RefreshCore.shouldRequestFix(locationEnabled = false, authorized = true))
        assertFalse(RefreshCore.shouldRequestFix(locationEnabled = true, authorized = false))
    }

    @Test fun updateManualCheckUpToDateAndMalformedDoNotPromptOrInstall() {
        var upPrompt = 0
        var upInstall = 0
        val up = UpdateFlow(211, fetch = { 211 }, prompt = { upPrompt++ }, install = { upInstall++ })
        up.run(UpdateTrigger.MANUAL_CHECK_TAP)
        assertEquals(1, up.fetchCalls)
        assertEquals(0, upPrompt)
        assertEquals(0, upInstall)
        assertEquals(0, up.pendingRemote)

        val failed = UpdateFlow(209, fetch = { null }, prompt = { upPrompt++ }, install = { upInstall++ })
        failed.run(UpdateTrigger.MANUAL_CHECK_TAP)
        assertEquals(1, failed.fetchCalls)
        assertEquals(0, upPrompt)
        assertEquals(0, upInstall)

        val approvedBeforeCheck = UpdateFlow(209, fetch = { 211 }, prompt = { upPrompt++ }, install = { upInstall++ })
        approvedBeforeCheck.run(UpdateTrigger.CONFIRMATION, approved = true)
        assertEquals(0, approvedBeforeCheck.installCalls)
    }

}
