package com.you.life360monitor

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import java.util.Locale

object AudioStateTrace {
    fun format(event: String, detail: String, atMs: Double, thread: String): String {
        val ts = String.format(Locale.US, "%.3f", atMs / 1000.0)
        val d = if (detail.isEmpty()) "" else " $detail"
        return "audio $event$d ts=$ts thread=$thread"
    }

    fun log(event: String, detail: String = "") {
        val line = format(event, detail, System.currentTimeMillis().toDouble(), Thread.currentThread().name)
        try { android.util.Log.i("AudioState", line) } catch (e: Exception) { }
    }
}

data class CallTransition(
    val action: String,
    val session: String,
    val direction: String,
    val duplicate: Boolean,
    val seconds: Double
)

class CallAudioCore {
    private data class ActiveCall(
        val session: String,
        val direction: String,
        val startedAt: Double,
        val aliases: MutableSet<String>,
        val recorded: Boolean
    )

    private val active = HashMap<String, ActiveCall>()
    private val aliasGroup = HashMap<String, String>()
    private val closedAt = HashMap<String, Double>()
    private var sequence = 0

    private fun groupKey(peer: String, direction: String, id: String): String {
        val p = peer.trim().lowercase(Locale.US)
        return if (p.isEmpty()) "$direction|id:$id" else "$direction|$p"
    }

    @Synchronized
    fun event(id: String, peer: String, direction: String, phase: String,
              at: Double, recordCalls: Boolean): CallTransition {
        val cleanId = id.trim()
        val alias = if (cleanId.isEmpty()) groupKey(peer, direction, id) else cleanId
        val group = groupKey(peer, direction, cleanId)
        if (phase == "start") {
            active[group]?.let { call ->
                call.aliases.add(alias)
                aliasGroup[alias] = group
                return CallTransition("", call.session, direction, true, 0.0)
            }
            closedAt[alias]?.let { closed ->
                if (at <= closed + 5) return CallTransition("", "", direction, true, 0.0)
            }
            sequence += 1
            val session = "call-$sequence"
            active[group] = ActiveCall(session, direction, at, mutableSetOf(alias), recordCalls)
            aliasGroup[alias] = group
            return CallTransition(if (recordCalls) "start" else "", if (recordCalls) session else "",
                direction, false, 0.0)
        }
        if (phase != "end") return CallTransition("", "", direction, true, 0.0)
        val g = aliasGroup[alias] ?: return CallTransition("", "", direction, true, 0.0)
        val call = active[g] ?: return CallTransition("", "", direction, true, 0.0)
        call.aliases.remove(alias)
        closedAt[alias] = at
        aliasGroup.remove(alias)
        if (call.aliases.isNotEmpty()) {
            return CallTransition("", call.session, call.direction, true, 0.0)
        }
        active.remove(g)
        val it = aliasGroup.entries.iterator()
        while (it.hasNext()) if (it.next().value == g) it.remove()
        val elapsed = maxOf(0.0, at - call.startedAt)
        return CallTransition(if (call.recorded) "stop" else "", call.session,
            call.direction, false, elapsed)
    }
}

/** Logs every AudioManager route callback so a stuck route change is visible in AudioState. */
class AudioRouteMonitor(context: Context) {
    private val am = context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val handler = Handler(Looper.getMainLooper())
    private var started = false
    private val callback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
            AudioStateTrace.log("route-added", describe(addedDevices))
        }
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
            AudioStateTrace.log("route-removed", describe(removedDevices))
        }
    }

    private fun describe(devices: Array<out AudioDeviceInfo>?): String =
        (devices ?: emptyArray()).joinToString(",") { "${it.type}:${it.productName}" }

    fun start() {
        if (started) return
        started = true
        try { am.registerAudioDeviceCallback(callback, handler) } catch (e: Exception) {
            AudioStateTrace.log("route-callback-failed", e.message ?: "error")
        }
        AudioStateTrace.log("route-monitor-start", "outputs=${describe(am.getDevices(AudioManager.GET_DEVICES_OUTPUTS))}")
    }

    fun stop() {
        if (!started) return
        started = false
        try { am.unregisterAudioDeviceCallback(callback) } catch (e: Exception) { }
        AudioStateTrace.log("route-monitor-stop")
    }
}

object AudioRecorderTrace {
    fun recorderState(kind: String, state: Int) {
        AudioStateTrace.log("$kind-state", "state=$state")
    }
    fun sessionActivation(api: String, active: Boolean, mode: String) {
        AudioStateTrace.log("session-activation", "api=$api active=$active mode=$mode")
    }
}


data class PcmWav(val sampleRate: Int, val channels: Int, val pcm: ByteArray)

object ClipPlaybackCore {
    fun parsePcm16Wav(bytes: ByteArray): PcmWav? {
        if (bytes.size <= 44) return null
        fun ascii(off: Int) = String(ByteArray(4) { bytes[off + it] }, Charsets.US_ASCII)
        fun u32(off: Int): Int = (bytes[off].toInt() and 0xff) or
            ((bytes[off + 1].toInt() and 0xff) shl 8) or
            ((bytes[off + 2].toInt() and 0xff) shl 16) or
            ((bytes[off + 3].toInt() and 0xff) shl 24)
        fun u16(off: Int): Int = (bytes[off].toInt() and 0xff) or ((bytes[off + 1].toInt() and 0xff) shl 8)
        if (ascii(0) != "RIFF" || ascii(8) != "WAVE") return null
        var off = 12
        var rate = 0
        var channels = 0
        var bits = 0
        var dataOff = -1
        var dataLen = 0
        while (off + 8 <= bytes.size) {
            val id = ascii(off)
            val len = u32(off + 4)
            off += 8
            if (len < 0 || off + len > bytes.size) return null
            if (id == "fmt ") {
                if (len < 16) return null
                val fmt = u16(off)
                channels = u16(off + 2)
                rate = u32(off + 4)
                bits = u16(off + 14)
                if (fmt != 1 || channels !in 1..2 || rate <= 0 || bits != 16) return null
            } else if (id == "data") {
                dataOff = off
                dataLen = len
                break
            }
            off += len + (len and 1)
        }
        if (channels == 0 || rate <= 0 || dataOff < 0 || dataLen <= 0 || dataOff + dataLen > bytes.size) return null
        return PcmWav(rate, channels, bytes.copyOfRange(dataOff, dataOff + dataLen))
    }
}
