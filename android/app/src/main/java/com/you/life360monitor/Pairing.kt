package com.you.life360monitor

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.NetworkInterface
import java.security.SecureRandom
import java.util.UUID

object Pairing {
    private fun prefs(ctx: Context) = ctx.getSharedPreferences("l360pair", 0)

    fun enrollmentToken(ctx: Context): String {
        val p = prefs(ctx)
        p.getString("enroll", null)?.let { return it }
        val v = UUID.randomUUID().toString().replace("-", "").take(24)
        p.edit().putString("enroll", v).commit()
        return v
    }

    fun sas(ctx: Context): String {
        val p = prefs(ctx)
        p.getString("sas", null)?.let { return it }
        val v = String.format("%06d", SecureRandom().nextInt(1_000_000))
        p.edit().putString("sas", v).commit()
        return v
    }

    private fun addresses(): Pair<String, String> {
        var tail = ""
        var lan = ""
        try {
            val ifs = NetworkInterface.getNetworkInterfaces()?.toList() ?: emptyList()
            for (nif in ifs) {
                if (!nif.isUp || nif.isLoopback) continue
                for (addr in nif.inetAddresses.toList()) {
                    val b = addr.address
                    if (b.size != 4) continue
                    val a = b[0].toInt() and 0xff
                    val c = b[1].toInt() and 0xff
                    val ip = addr.hostAddress ?: continue
                    if (a == 100 && c in 64..127) { if (tail.isEmpty()) tail = ip }
                    else if (a == 10 || (a == 192 && c == 168) || (a == 172 && c in 16..31)) { if (lan.isEmpty()) lan = ip }
                }
            }
        } catch (e: Exception) {}
        return Pair(tail, lan)
    }

    fun magicDns(ip: String): String = try {
        val name = java.net.InetAddress.getByName(ip).canonicalHostName
        if (name != ip && name.contains(".")) name else ip
    } catch (e: Exception) { ip }

    fun payload(ctx: Context): JSONObject {
        val pair = addresses()
        val tail = pair.first
        val lan = pair.second
        val host = when {
            tail.isNotEmpty() -> magicDns(tail)
            lan.isNotEmpty() -> lan
            else -> "127.0.0.1"
        }
        return JSONObject()
            .put("host", host)
            .put("magic_dns", if (tail.isNotEmpty()) host else "")
            .put("tailscale_host", tail)
            .put("lan_host", lan)
            .put("port", 8080)
            .put("tls", false)
            .put("enrollment_token", enrollmentToken(ctx))
            .put("sas", sas(ctx))
            .put("url", "ws://$host:8080/mqtt")
    }

    fun qrPng(text: String, size: Int = 512): ByteArray {
        val matrix = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, size, size, mapOf(com.google.zxing.EncodeHintType.MARGIN to 1))
        val pixels = IntArray(size * size)
        for (y in 0 until size) for (x in 0 until size) {
            pixels[y * size + x] = if (matrix.get(x, y)) Color.BLACK else Color.WHITE
        }
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        bmp.setPixels(pixels, 0, size, 0, 0, size, size)
        val out = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
        return out.toByteArray()
    }
}
