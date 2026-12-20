package com.you.life360monitor

enum class TransportMode { tailnet, publicFallback, localOnly }

data class TransportTransition(val from: TransportMode, val to: TransportMode, val at: Double, val latencyMs: Double? = null)

class TransportState(
    initial: TransportMode = TransportMode.tailnet,
    fallbackEnabled: Boolean = true,
    private val clock: () -> Double,
    private val persist: ((TransportMode) -> Unit)? = null
) {
    var mode: TransportMode = if (fallbackEnabled) initial else TransportMode.localOnly
        private set
    private var fallback = fallbackEnabled
    private val failures = ArrayList<Double>()
    private var successes = 0
    private var lastTransitionAt = -1e12
    var outboxCount = 0
        private set
    val probeInterval: Double get() = if (mode == TransportMode.tailnet) 300.0 else 60.0

    fun setFallbackEnabled(on: Boolean): TransportTransition? {
        fallback = on
        return if (on) null else force(TransportMode.localOnly, clock(), null)
    }

    fun recordProbe(ok: Boolean, publicOk: Boolean = true, latencyMs: Double? = null, at: Double? = null): TransportTransition? {
        val t = at ?: clock()
        if (!fallback) return active(TransportMode.localOnly, t, latencyMs)
        if (!ok && !publicOk) return active(TransportMode.localOnly, t, latencyMs)
        if (ok) {
            failures.clear(); successes++
            if (mode != TransportMode.tailnet && successes >= 3) return active(TransportMode.tailnet, t, latencyMs)
            return null
        }
        successes = 0
        failures.add(t)
        failures.removeAll { t - it > 90.0 }
        if (mode == TransportMode.tailnet && failures.size >= 2) return active(TransportMode.publicFallback, t, latencyMs)
        return null
    }

    fun switchNow(at: Double? = null): TransportTransition? = if (!fallback) null else force(TransportMode.publicFallback, at ?: clock(), null)
    fun pinTailnet(at: Double? = null): TransportTransition? = force(TransportMode.tailnet, at ?: clock(), null)
    fun enqueueOutbox() { outboxCount++ }
    fun drainOutboxIfConnected(): Int { if (mode == TransportMode.localOnly) return 0; val n = outboxCount; outboxCount = 0; return n }

    private fun active(target: TransportMode, now: Double, latency: Double?): TransportTransition? {
        if (target == mode || now - lastTransitionAt < 15.0) return null
        return force(target, now, latency)
    }

    private fun force(target: TransportMode, now: Double, latency: Double?): TransportTransition? {
        if (target == mode) return null
        val from = mode
        mode = target; lastTransitionAt = now; failures.clear(); successes = 0
        persist?.invoke(target)
        return TransportTransition(from, target, now, latency)
    }
}

data class TransportChunk(val seq: Int, val total: Int, val data: ByteArray)

object TransportChunker {
    fun split(data: ByteArray, max: Int = 32 * 1024): List<TransportChunk> {
        if (data.isEmpty()) return listOf(TransportChunk(0, 1, ByteArray(0)))
        val out = ArrayList<TransportChunk>()
        var off = 0
        while (off < data.size) {
            val end = minOf(data.size, off + max)
            out.add(TransportChunk(out.size, 0, data.copyOfRange(off, end)))
            off = end
        }
        return out.map { TransportChunk(it.seq, out.size, it.data) }
    }
    fun reassemble(chunks: List<TransportChunk>): ByteArray? {
        val total = chunks.firstOrNull()?.total ?: return null
        if (total <= 0 || chunks.size != total) return null
        val sorted = chunks.sortedBy { it.seq }
        if (sorted.withIndex().any { it.value.seq != it.index || it.value.total != total }) return null
        val out = java.io.ByteArrayOutputStream()
        sorted.forEach { out.write(it.data) }
        return out.toByteArray()
    }
}

class RateLimitBackoff {
    private val steps = doubleArrayOf(5.0, 15.0, 45.0, 60.0)
    private var idx = 0
    fun next(): Double { val v = steps[minOf(idx, steps.size - 1)]; if (idx < steps.size - 1) idx++; return v }
    fun reset() { idx = 0 }
}
