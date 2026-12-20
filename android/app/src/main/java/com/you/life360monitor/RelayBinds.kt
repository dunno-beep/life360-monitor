package com.you.life360monitor

import java.net.Inet4Address
import java.net.NetworkInterface

enum class RelayBindKind { LAN, TAILNET, LOOPBACK }

data class RelayBind(val host: String, val kind: RelayBindKind)

data class RelayIface(val name: String, val addresses: List<String>)

/**
 * Explicit relay listeners: the LAN address is kept for the same-room path,
 * and the Tailscale interface gets its own second listener. 127.0.0.1 is added
 * only for on-device self-checks/dashboard and is never a wildcard bind.
 */
object RelayBinds {
    const val PORT = 8080
    const val LOOPBACK = "127.0.0.1"

    private fun octets(host: String): IntArray? {
        val p = host.split('.').map { it.toIntOrNull() ?: return null }
        if (p.size != 4 || p.any { it !in 0..255 }) return null
        return p.toIntArray()
    }

    fun isTailnet(host: String): Boolean {
        val o = octets(host) ?: return false
        return o[0] == 100 && o[1] in 64..127
    }

    fun isLan(host: String): Boolean {
        val o = octets(host) ?: return false
        return o[0] == 10 ||
            (o[0] == 172 && o[1] in 16..31) ||
            (o[0] == 192 && o[1] == 168)
    }

    /** Dual-bind plan: LAN listener first, tailnet interface listener second. */
    fun plan(interfaces: List<RelayIface>): List<RelayBind> {
        val sorted = interfaces.sortedBy { it.name }
        val lan = sorted.asSequence().flatMap { it.addresses.asSequence() }.firstOrNull { isLan(it) }
        val tail = sorted.asSequence().flatMap { it.addresses.asSequence() }.firstOrNull { isTailnet(it) }
        val out = ArrayList<RelayBind>(2)
        if (lan != null) out.add(RelayBind(lan, RelayBindKind.LAN))
        if (tail != null) out.add(RelayBind(tail, RelayBindKind.TAILNET))
        return out
    }

    /** Listener list including the loopback listener used by the WebView/self-checks. */
    fun forServer(interfaces: List<RelayIface> = enumerate()): List<RelayBind> {
        val out = plan(interfaces).toMutableList()
        out.add(RelayBind(LOOPBACK, RelayBindKind.LOOPBACK))
        return out.distinctBy { it.host }
    }

    fun enumerate(): List<RelayIface> = try {
        val all = NetworkInterface.getNetworkInterfaces()?.toList() ?: emptyList()
        all.filter { it.isUp && !it.isLoopback }
            .map { nif ->
                RelayIface(
                    nif.name ?: "",
                    nif.inetAddresses.toList().filterIsInstance<Inet4Address>()
                        .mapNotNull { it.hostAddress?.substringBefore('%') }
                )
            }
    } catch (e: Exception) { emptyList() }
}
