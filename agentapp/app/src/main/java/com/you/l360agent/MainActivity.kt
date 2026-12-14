package com.you.l360agent

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.Settings
import android.text.method.ScrollingMovementMethod
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

class MainActivity : Activity() {
    private lateinit var task: EditText
    private lateinit var key: EditText
    private lateinit var out: TextView
    private lateinit var sv: ScrollView
    private val prefs by lazy { getSharedPreferences("agent", 0) }
    private fun log(s: String) = runOnUiThread { out.append(s + "\n"); sv.post { sv.fullScroll(ScrollView.FOCUS_DOWN) } }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        if (Build.VERSION.SDK_INT >= 30 && !Environment.isExternalStorageManager())
            startActivity(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:$packageName")))
        val p = (16 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(p, p, p, p) }
        task = EditText(this).apply { hint = "what to build"; setMinLines(3) }
        key = EditText(this).apply { hint = "anthropic api key"; setText(prefs.getString("key", "")); setSingleLine() }
        val run = Button(this).apply { text = "Run" }
        out = TextView(this).apply { movementMethod = ScrollingMovementMethod(); textSize = 11f }
        sv = ScrollView(this).apply { addView(out) }
        root.addView(task); root.addView(key); root.addView(run)
        root.addView(sv, LinearLayout.LayoutParams(-1, 0, 1f))
        setContentView(root)
        log(Termux.init().ifEmpty { "bridge ready" })
        run.setOnClickListener {
            val k = key.text.toString().trim(); val t = task.text.toString().trim()
            if (k.isEmpty() || t.isEmpty()) return@setOnClickListener log("need key and task")
            prefs.edit().putString("key", k).apply()
            run.isEnabled = false
            Thread {
                try { Agent(this, ::log).loop(k, t) } catch (e: Exception) { log("ERR ${e.message}") }
                runOnUiThread { run.isEnabled = true }
            }.start()
        }
    }
}
