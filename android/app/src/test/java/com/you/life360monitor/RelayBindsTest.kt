package com.you.life360monitor

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayBindsTest {
    @Test fun tailnetRangeMatchesCgnatOnly() {
        assertTrue(RelayBinds.isTailnet("100.64.0.1"))
        assertTrue(RelayBinds.isTailnet("100.127.255.254"))
        assertFalse(RelayBinds.isTailnet("100.63.255.255"))
        assertFalse(RelayBinds.isTailnet("100.128.0.1"))
        assertFalse(RelayBinds.isTailnet("8.8.8.8"))
    }

    @Test fun lanRangeMatchesPrivateIpv4Only() {
        assertTrue(RelayBinds.isLan("10.0.0.2"))
        assertTrue(RelayBinds.isLan("172.16.0.1"))
        assertTrue(RelayBinds.isLan("172.31.255.254"))
        assertTrue(RelayBinds.isLan("192.168.1.5"))
        assertFalse(RelayBinds.isLan("172.32.0.1"))
        assertFalse(RelayBinds.isLan("100.64.0.1"))
        assertFalse(RelayBinds.isLan("203.0.113.9"))
    }

    @Test fun dualBindPlanPutsLanFirstAndTailnetSecondAndNeverWildcard() {
        val plan = RelayBinds.plan(listOf(
            RelayIface("tailscale0", listOf("100.101.102.103")),
            RelayIface("rmnet_data0", listOf("203.0.113.9")),
            RelayIface("wlan0", listOf("192.168.1.20"))
        ))
        assertEquals(listOf(
            RelayBind("192.168.1.20", RelayBindKind.LAN),
            RelayBind("100.101.102.103", RelayBindKind.TAILNET)
        ), plan)
        assertTrue(plan.none { it.host == "0.0.0.0" || it.host == "::" || it.host == "*" })
    }

    @Test fun missingTailnetStillKeepsLanAndAddsLoopbackForLocalUse() {
        val binds = RelayBinds.forServer(listOf(RelayIface("wlan0", listOf("10.1.2.3"))))
        assertEquals(listOf(
            RelayBind("10.1.2.3", RelayBindKind.LAN),
            RelayBind("127.0.0.1", RelayBindKind.LOOPBACK)
        ), binds)
        assertEquals(listOf(RelayBind("127.0.0.1", RelayBindKind.LOOPBACK)),
            RelayBinds.forServer(emptyList()))
    }

    @Test fun onlyOneLanAndOneTailnetListenerAreChosen() {
        val plan = RelayBinds.plan(listOf(
            RelayIface("wlan0", listOf("192.168.1.20", "192.168.1.21")),
            RelayIface("tailscale0", listOf("100.64.1.2", "100.64.1.3"))
        ))
        assertEquals(2, plan.size)
        assertEquals(RelayBindKind.LAN, plan[0].kind)
        assertEquals(RelayBindKind.TAILNET, plan[1].kind)
    }
}
