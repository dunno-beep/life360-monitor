package com.you.life360monitor

import org.json.JSONArray
import org.json.JSONObject
import java.io.File

interface RelayKV {
    fun getString(key: String): String?
    fun putStringNow(key: String, value: String)
}

class AndroidRelayKV(private val prefs: android.content.SharedPreferences) : RelayKV {
    override fun getString(key: String): String? = prefs.getString(key, null)
    override fun putStringNow(key: String, value: String) {
        prefs.edit().putString(key, value).commit()
    }
}

class SeenIdStore(
    private val kv: RelayKV? = null,
    private val key: String = "seenIds",
    private val limit: Int = 2000
) {
    val ids = LinkedHashSet<String>()

    @Synchronized
    fun restore() {
        ids.clear()
        val arr = try { JSONArray(kv?.getString(key) ?: "[]") } catch (e: Exception) { JSONArray() }
        for (i in 0 until arr.length()) {
            val id = arr.optString(i)
            if (id.isEmpty()) continue
            ids.add(id)
            while (ids.size > limit) {
                val it = ids.iterator()
                if (it.hasNext()) { it.next(); it.remove() }
            }
        }
    }

    @Synchronized
    fun firstSeen(id: String): Boolean {
        if (id.isEmpty()) return true
        if (!ids.add(id)) return false
        while (ids.size > limit) {
            val it = ids.iterator()
            if (it.hasNext()) { it.next(); it.remove() }
        }
        return true
    }

    @Synchronized
    fun toJson(): String {
        val arr = JSONArray()
        ids.forEach { arr.put(it) }
        return arr.toString()
    }

    @Synchronized
    fun save() { kv?.putStringNow(key, toJson()) }
}

data class ClipSweepFile(val name: String, val bytes: Long, val modified: Long)

object ClipSweepRules {
    const val DAY_MS = 86_400_000L

    fun retentionDays(settings: JSONObject?): Int =
        (settings?.optInt("clipRetentionDays", 90) ?: 90).coerceIn(1, 90)

    fun capBytes(settings: JSONObject?): Long =
        ((settings?.optInt("clipCapMB", 500) ?: 500).coerceIn(50, 4000)).toLong() * 1024L * 1024L

    fun cutoff(settings: JSONObject?, nowMs: Long): Long =
        nowMs - retentionDays(settings) * DAY_MS

    fun plan(files: List<ClipSweepFile>, settings: JSONObject?, nowMs: Long): List<String> {
        val cut = cutoff(settings, nowMs)
        val removed = LinkedHashSet<String>()
        files.filter { it.modified < cut }.forEach { removed.add(it.name) }
        val remaining = files.filter { !removed.contains(it.name) }
        var total = remaining.sumOf { it.bytes.coerceAtLeast(0L) }
        val cap = capBytes(settings)
        remaining.sortedWith(compareBy<ClipSweepFile> { it.modified }.thenBy { it.name }).forEach { f ->
            if (total > cap) {
                total -= f.bytes.coerceAtLeast(0L)
                removed.add(f.name)
            }
        }
        return removed.toList()
    }
}

class ClipCatalog(
    private val dir: File,
    private val kv: RelayKV? = null,
    private val key: String = "clips",
    private val limit: Int = 200
) {
    val clips = ArrayDeque<JSONObject>()

    fun restore() {
        clips.clear()
        val seen = HashSet<String>()
        val stored = try { JSONArray(kv?.getString(key) ?: "[]") } catch (e: Exception) { JSONArray() }
        for (i in 0 until stored.length()) {
            val o = stored.optJSONObject(i) ?: continue
            val name = o.optString("name")
            if (!validName(name) || !seen.add(name)) continue
            val f = File(dir, name)
            if (!f.isFile) { seen.remove(name); continue }
            val size = f.length()
            if (size <= 44 || size > SavePolicy.MAX_WAV_BYTES) { seen.remove(name); continue }
            val bytes = try { f.readBytes() } catch (e: Exception) { null }
            if (bytes == null || !SavePolicy.isWav(bytes)) { seen.remove(name); continue }
            if (!o.has("at")) o.put("at", f.lastModified())
            if (!o.has("bytes")) o.put("bytes", bytes.size)
            clips.addLast(o)
        }
        dir.listFiles()?.sortedBy { it.lastModified() }?.forEach { f ->
            if (!f.isFile || !f.name.endsWith(".wav") || seen.contains(f.name) || !validName(f.name)) return@forEach
            val size = f.length()
            if (size <= 44 || size > SavePolicy.MAX_WAV_BYTES) return@forEach
            val bytes = try { f.readBytes() } catch (e: Exception) { null } ?: return@forEach
            if (!SavePolicy.isWav(bytes)) return@forEach
            seen.add(f.name)
            clips.addLast(JSONObject()
                .put("type", "clip")
                .put("name", f.name)
                .put("seconds", (bytes.size - 44).coerceAtLeast(0) / 32000.0)
                .put("session", "-")
                .put("bytes", bytes.size)
                .put("at", f.lastModified()))
        }
        val sorted = clips.sortedByDescending { it.optLong("at") }
        clips.clear()
        sorted.take(limit).forEach { clips.addLast(it) }
    }

    fun upsert(item: JSONObject): Boolean {
        val name = item.optString("name")
        if (!validName(name)) return false
        clips.removeAll { it.optString("name") == name }
        clips.addFirst(item)
        while (clips.size > limit) clips.removeLast()
        return true
    }

    fun remove(predicate: (JSONObject) -> Boolean) {
        clips.removeAll(predicate)
    }

    fun toJson(): String {
        val arr = JSONArray()
        clips.forEach { arr.put(it) }
        return arr.toString()
    }

    fun save() { kv?.putStringNow(key, toJson()) }

    private fun validName(name: String): Boolean =
        name.isNotEmpty() && name == name.substringAfterLast('/') && name == name.substringAfterLast('\\') && name != "." && name != ".."
}

class RelayMetaStore(private val kv: RelayKV? = null, private val key: String = "meta") {
    var photo: String? = null
    var gps: JSONObject? = null
    val keys = ArrayDeque<String>()
    val keyIds = ArrayDeque<String>()
    val keyAts = ArrayDeque<Long>()
    val keySessions = ArrayDeque<String>()
    val hist = ArrayDeque<JSONObject>()
    val alerts = ArrayDeque<JSONObject>()
    val health = JSONObject()

    fun restore() {
        photo = null; gps = null; keys.clear(); keyIds.clear(); keyAts.clear(); keySessions.clear(); hist.clear(); alerts.clear()
        val root = try { JSONObject(kv?.getString(key) ?: "{}") } catch (e: Exception) { JSONObject() }
        val p = root.optString("photo")
        if (p.isNotEmpty()) {
            try { if (SavePolicy.isJpeg(java.util.Base64.getDecoder().decode(p))) photo = p } catch (e: Exception) { }
        }
        root.optJSONObject("gps")?.let { gps = it }
        root.optJSONArray("keys")?.let { arr -> for (i in 0 until minOf(arr.length(), 2000)) keys.addLast(arr.optString(i)) }
        root.optJSONArray("keyIds")?.let { arr ->
            for (i in 0 until minOf(arr.length(), 2000)) {
                val id = arr.optString(i).trim().take(100)
                if (id.isNotEmpty()) keyIds.addLast(id)
            }
        }
        while (keyIds.size < keys.size) {
            val i = keyIds.size
            val line = keys.elementAt(i)
            keyIds.addLast("legacy-" + i + "-" + Integer.toHexString((i.toString() + "|" + line).hashCode()))
        }
        while (keyIds.size > keys.size) keyIds.removeLast()
        root.optJSONArray("keyAts")?.let { arr -> for (i in 0 until minOf(arr.length(), 2000)) keyAts.addLast(arr.optLong(i, 0L)) }
        while (keyAts.size < keys.size) keyAts.addLast(0L)
        while (keyAts.size > keys.size) keyAts.removeLast()
        root.optJSONArray("keySessions")?.let { arr -> for (i in 0 until minOf(arr.length(), 2000)) keySessions.addLast(arr.optString(i).take(32)) }
        while (keySessions.size < keys.size) keySessions.addLast("")
        while (keySessions.size > keys.size) keySessions.removeLast()
        root.optJSONArray("hist")?.let { arr -> for (i in 0 until minOf(arr.length(), 500)) arr.optJSONObject(i)?.let { hist.addLast(it) } }
        root.optJSONArray("alerts")?.let { arr -> for (i in 0 until minOf(arr.length(), 200)) arr.optJSONObject(i)?.let { alerts.addLast(it) } }
        root.optJSONObject("health")?.let { h ->
            val ks = h.keys()
            while (ks.hasNext()) {
                val k = ks.next()
                if (k == "screenTime") continue
                health.put(k, h.get(k))
            }
        }
    }

    fun save() {
        val root = JSONObject()
        photo?.let { root.put("photo", it) }
        gps?.let { root.put("gps", it) }
        root.put("keys", JSONArray().also { a -> keys.forEach { a.put(it) } })
        root.put("keyIds", JSONArray().also { a -> keyIds.forEach { a.put(it) } })
        root.put("keyAts", JSONArray().also { a -> keyAts.forEach { a.put(it) } })
        root.put("keySessions", JSONArray().also { a -> keySessions.forEach { a.put(it) } })
        root.put("hist", JSONArray().also { a -> hist.forEach { a.put(it) } })
        root.put("alerts", JSONArray().also { a -> alerts.forEach { a.put(it) } })
        root.put("health", health)
        kv?.putStringNow(key, root.toString())
    }
}

object PendingBinCore {
    fun isVideo(d: ByteArray): Boolean = d.isNotEmpty() && (d[0].toInt() and 0xff) == 0x01

    fun evict(items: ArrayDeque<ByteArray>, cap: Int = 200) {
        while (items.size > cap) {
            var removed = false
            val it = items.iterator()
            while (it.hasNext()) {
                if (isVideo(it.next())) { it.remove(); removed = true; break }
            }
            if (!removed) break
        }
    }
}

class RetryPolicy(private val baseMs: Long = 5_000L, private val maxMs: Long = 60_000L) {
    fun delayMs(attempt: Int): Long {
        val n = attempt.coerceIn(0, 12)
        var d = baseMs
        repeat(n) { d = if (d > maxMs / 2) maxMs else d * 2 }
        return d.coerceAtMost(maxMs)
    }
}


class CounterCommitCore(
    private val schedule: (Runnable) -> Unit,
    private val onFlush: () -> Unit
) {
    private var pending = false
    private var scheduled = false
    private val task = Runnable { flush() }

    @Synchronized
    fun mark() {
        pending = true
        if (!scheduled) {
            scheduled = true
            schedule(task)
        }
    }

    @Synchronized
    fun flush() {
        if (!pending) return
        pending = false
        scheduled = false
        onFlush()
    }
}

object CounterCommit {
    private val lock = Any()
    private val editors = HashMap<android.content.SharedPreferences, android.content.SharedPreferences.Editor>()
    private val handler = android.os.Handler(android.os.Looper.getMainLooper())
    private val core = CounterCommitCore({ task -> handler.postDelayed(task, 500) }, { commitAll() })

    fun stage(prefs: android.content.SharedPreferences, block: (android.content.SharedPreferences.Editor) -> Unit) {
        synchronized(lock) {
            val e = editors.getOrPut(prefs) { prefs.edit() }
            block(e)
        }
        core.mark()
    }

    private fun commitAll() {
        val list: List<android.content.SharedPreferences.Editor>
        synchronized(lock) {
            list = editors.values.toList()
            editors.clear()
        }
        for (e in list) e.commit()
    }

    fun flush() { core.flush() }
}
