package com.you.l360agent

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.net.HttpURLConnection
import java.net.URL

class Agent(private val ctx: Context, private val log: (String) -> Unit) {

    private val tools = JSONArray().apply {
        put(t("read", "Read a repo file", "path"))
        put(t2("write", "Overwrite a repo file", "path", "content"))
        put(t("verify", "Run build.sh then verify.sh", null))
        put(t("stat", "git diff --stat", null))
    }

    private fun t(n: String, d: String, a: String?) = JSONObject().apply {
        put("name", n); put("description", d)
        put("input_schema", JSONObject().apply {
            put("type", "object")
            put("properties", JSONObject().apply { if (a != null) put(a, JSONObject().put("type", "string")) })
            if (a != null) put("required", JSONArray().put(a))
        })
    }

    private fun t2(n: String, d: String, a: String, b: String) = JSONObject().apply {
        put("name", n); put("description", d)
        put("input_schema", JSONObject().apply {
            put("type", "object")
            put("properties", JSONObject().apply {
                put(a, JSONObject().put("type", "string")); put(b, JSONObject().put("type", "string"))
            })
            put("required", JSONArray().put(a).put(b))
        })
    }

    private val sys = "Edit the repo at ${Termux.repo}. Read before writing; writes replace whole files. " +
        "verify runs build.sh then verify.sh. Never edit the android assets dashboard copies. " +
        "Smallest change. Output only code, no summaries. Swift cannot be compiled here."

    fun loop(key: String, task: String, max: Int = 24) {
        val msgs = JSONArray().put(JSONObject().put("role", "user").put("content", task))
        for (step in 1..max) {
            val r = post(key, msgs) ?: return log("api failed")
            val blocks = r.optJSONArray("content") ?: return log("no content")
            val res = JSONArray()
            var txt = ""
            for (i in 0 until blocks.length()) {
                val b = blocks.getJSONObject(i)
                when (b.optString("type")) {
                    "text" -> txt += b.optString("text")
                    "tool_use" -> {
                        val out = when (b.optString("name")) {
                            "read" -> Termux.read(ctx, b.optJSONObject("input")?.optString("path") ?: "")
                            "write" -> Termux.write(ctx, b.optJSONObject("input")?.optString("path") ?: "",
                                b.optJSONObject("input")?.optString("content") ?: "")
                            "verify" -> Termux.run(ctx, "bash build.sh && bash verify.sh").let { "rc=${it.first}\n" + it.second.takeLast(6000) }
                            else -> Termux.run(ctx, "git diff --stat").second
                        }
                        log("[$step] ${b.optString("name")} -> ${out.take(140)}")
                        res.put(JSONObject().put("type", "tool_result").put("tool_use_id", b.optString("id")).put("content", out))
                    }
                }
            }
            if (txt.isNotBlank()) log(txt)
            if (res.length() == 0) return
            msgs.put(JSONObject().put("role", "assistant").put("content", blocks))
            msgs.put(JSONObject().put("role", "user").put("content", res))
        }
        log("step cap")
    }

    private fun post(key: String, msgs: JSONArray): JSONObject? = try {
        val body = JSONObject().apply {
            put("model", "claude-sonnet-4-5"); put("max_tokens", 8000); put("temperature", 1.0)
            put("system", sys); put("tools", tools); put("messages", msgs)
        }.toString()
        val c = URL("https://api.anthropic.com/v1/messages").openConnection() as HttpURLConnection
        c.requestMethod = "POST"; c.connectTimeout = 30_000; c.readTimeout = 600_000
        c.setRequestProperty("x-api-key", key)
        c.setRequestProperty("anthropic-version", "2023-06-01")
        c.setRequestProperty("content-type", "application/json")
        c.doOutput = true
        c.outputStream.use { it.write(body.toByteArray()) }
        val s = (if (c.responseCode in 200..299) c.inputStream else c.errorStream).bufferedReader().use(BufferedReader::readText)
        JSONObject(s)
    } catch (e: Exception) { log("net: ${e.message}"); null }
}
