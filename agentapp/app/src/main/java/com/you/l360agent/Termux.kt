package com.you.l360agent

import android.content.Context
import android.content.Intent
import java.io.File

object Termux {
    val stage = File("/sdcard/l360agent")
    val repo = "/data/data/com.termux/files/home/life360-monitor"
    private const val BASH = "/data/data/com.termux/files/usr/bin/bash"

    fun init(): String {
        stage.mkdirs()
        return if (File(BASH).exists()) "" else "Termux not installed"
    }

    fun run(ctx: Context, cmd: String, timeoutMs: Long = 300_000): Pair<Int, String> {
        stage.mkdirs()
        val rc = File(stage, "rc").apply { delete() }
        val out = File(stage, "out.txt").apply { delete() }
        val script = File(stage, "cmd.sh").apply { writeText("cd \"\$1\" || exit 90\n\$2 > \"\$3\" 2>&1\necho \$? > \"\$4\"\n") }
        val i = Intent("com.termux.RUN_COMMAND").apply {
            setPackage("com.termux")
            putExtra("com.termux.RUN_COMMAND_PATH", BASH)
            putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arrayOf(script.absolutePath, repo, cmd, out.absolutePath, rc.absolutePath))
            putExtra("com.termux.RUN_COMMAND_WORKDIR", repo)
            putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
            putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "0")
        }
        ctx.startService(Intent().setClassName("com.termux", "com.termux.app.RunCommandService").replaceExtras(i))
        val end = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < end) {
            if (rc.exists()) {
                val code = rc.readText().trim().toIntOrNull() ?: -1
                return code to (if (out.exists()) out.readText() else "")
            }
            Thread.sleep(150)
        }
        return -1 to "timeout"
    }

    fun read(ctx: Context, path: String) = run(ctx, "cat -- $path", 20_000).second

    fun write(ctx: Context, path: String, content: String): String {
        stage.mkdirs()
        val s = File(stage, "stage.txt").apply { writeText(content) }
        val (c, o) = run(ctx, "mkdir -p \"$(dirname $path)\" && cp ${s.absolutePath} $path", 30_000)
        return if (c == 0) "wrote $path" else "ERROR $c $o"
    }
}
