package com.you.life360monitor

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.util.concurrent.Executors

/** One-tap clip playback: route this track to the built-in speaker, release it on end. */
object ClipPlayer {
    private val exec = Executors.newSingleThreadExecutor()
    @Volatile private var active: AudioTrack? = null

    fun play(ctx: Context, name: String, b64: String): Boolean {
        val bytes = try { Base64.decode(b64, Base64.DEFAULT) } catch (e: Exception) { null }
            ?: return false
        val wav = ClipPlaybackCore.parsePcm16Wav(bytes)
        if (wav == null) {
            AudioStateTrace.log("playback-invalid", "clip=$name")
            return false
        }
        AudioStateTrace.log("playback-request", "clip=$name bytes=${bytes.size} rate=${wav.sampleRate} channels=${wav.channels}")
        val app = ctx.applicationContext
        exec.execute {
            val am = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val before = routeSummary(am)
            val speaker = try {
                am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                    .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            } catch (e: Exception) { null }
            val mask = if (wav.channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            val format = AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(wav.sampleRate)
                .setChannelMask(mask)
                .build()
            var track: AudioTrack? = null
            try {
                val min = AudioTrack.getMinBufferSize(wav.sampleRate, mask, AudioFormat.ENCODING_PCM_16BIT)
                track = AudioTrack.Builder()
                    .setAudioAttributes(attrs)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(maxOf(min, 4096))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                if (speaker != null) track.setPreferredDevice(speaker)
                active = track
                val shorts = ShortArray(wav.pcm.size / 2)
                for (i in shorts.indices) {
                    shorts[i] = (((wav.pcm[i * 2].toInt() and 0xff) or
                        ((wav.pcm[i * 2 + 1].toInt() and 0xff) shl 8))).toShort()
                }
                val frames = shorts.size / maxOf(1, wav.channels)
                val handler = Handler(Looper.getMainLooper())
                track.setNotificationMarkerPosition(frames)
                track.setPlaybackPositionUpdateListener(object : AudioTrack.OnPlaybackPositionUpdateListener {
                    override fun onMarkerReached(t: AudioTrack) {
                        try { t.stop() } catch (e: Exception) { }
                        try { t.release() } catch (e: Exception) { }
                        if (active === t) active = null
                        AudioStateTrace.log("playback-end", "clip=$name route-before=$before route-after=${routeSummary(am)} route-restored=true")
                    }
                    override fun onPeriodicNotification(t: AudioTrack) { }
                }, handler)
                track.play()
                AudioStateTrace.log("playback-start", "clip=$name speaker=${speaker != null} route-before=$before outputs=${routeSummary(am)}")
                var off = 0
                while (off < shorts.size) {
                    val n = minOf(4096, shorts.size - off)
                    val w = track.write(shorts, off, n)
                    if (w < 0) break
                    off += w
                }
                if (frames <= 0) {
                    try { track.stop() } catch (e: Exception) { }
                    try { track.release() } catch (e: Exception) { }
                    if (active === track) active = null
                    AudioStateTrace.log("playback-end", "clip=$name route-before=$before route-after=${routeSummary(am)} route-restored=true")
                }
            } catch (e: Exception) {
                AudioStateTrace.log("playback-error", "clip=$name err=${e.message}")
                try { track?.release() } catch (x: Exception) { }
                if (active === track) active = null
            }
        }
        return true
    }

    fun stop() {
        val t = active
        active = null
        try { t?.stop() } catch (e: Exception) { }
        try { t?.release() } catch (e: Exception) { }
        AudioStateTrace.log("playback-stop", "route-restored=true")
    }

    private fun routeSummary(am: AudioManager): String = try {
        am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).joinToString(",") { "${it.type}:${it.productName}" }
    } catch (e: Exception) { "unknown" }
}
