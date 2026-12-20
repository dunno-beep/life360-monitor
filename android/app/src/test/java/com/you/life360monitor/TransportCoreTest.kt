package com.you.life360monitor

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TransportCoreTest {
    @Test fun degradeAfterTwoFailuresInside90sAndNotOne() {
        var now = 0.0
        val s = TransportState(clock = { now })
        assertNull(s.recordProbe(false, at = 1.0))
        assertEquals(TransportMode.publicFallback, s.recordProbe(false, at = 10.0)?.to)
    }

    @Test fun promoteAfterThreeSuccessesAndDwellBlocksFlapping() {
        val s = TransportState(clock = { 0.0 })
        s.recordProbe(false, at = 1.0)
        s.recordProbe(false, at = 2.0)
        assertEquals(TransportMode.publicFallback, s.mode)
        assertNull(s.recordProbe(true, at = 3.0))
        assertNull(s.recordProbe(true, at = 4.0))
        assertNull(s.recordProbe(true, at = 5.0)) // dwell < 15s
        assertEquals(TransportMode.tailnet, s.recordProbe(true, at = 18.0)?.to)
        assertNull(s.recordProbe(false, at = 19.0))
        assertNull(s.recordProbe(false, at = 20.0)) // dwell blocks re-degrade
        assertEquals(TransportMode.tailnet, s.mode)
    }

    @Test fun localOnlyGrowsOutboxWithZeroLoss() {
        val s = TransportState(clock = { 0.0 })
        assertEquals(TransportMode.localOnly, s.setFallbackEnabled(false)?.to)
        repeat(3) { s.enqueueOutbox() }
        assertEquals(0, s.drainOutboxIfConnected())
        assertEquals(3, s.outboxCount)
    }

    @Test fun chunkAbove32KRoundTripsByteExact() {
        val data = ByteArray(70000) { (it % 251).toByte() }
        val chunks = TransportChunker.split(data)
        assertEquals(3, chunks.size)
        assertTrue(chunks.all { it.data.size <= 32 * 1024 })
        assertArrayEquals(data, TransportChunker.reassemble(chunks))
    }

    @Test fun backoffWalksAndHoldsAt60() {
        val b = RateLimitBackoff()
        assertEquals(listOf(5.0, 15.0, 45.0, 60.0, 60.0), listOf(5.0, 5.76, 5.8, 5.4, 5.0).map { b.next() })
    }
}
