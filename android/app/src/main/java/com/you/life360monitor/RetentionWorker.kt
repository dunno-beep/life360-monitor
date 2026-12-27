package com.you.life360monitor

import android.content.Context
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import org.json.JSONObject
import java.io.File
import java.util.concurrent.TimeUnit

object RetentionScheduler {
    fun schedule(ctx: Context) {
        try {
            val req = PeriodicWorkRequestBuilder<RetentionWorker>(1, TimeUnit.DAYS).build()
            WorkManager.getInstance(ctx).enqueueUniquePeriodicWork(
                "l360-retention", ExistingPeriodicWorkPolicy.KEEP, req)
        } catch (e: Exception) {}
    }
}

class RetentionWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    override fun doWork(): Result {
        try {
            val prefs = applicationContext.getSharedPreferences("l360relay", 0)
            val settings = try { JSONObject(prefs.getString("settings", "{}") ?: "{}") } catch (e: Exception) { JSONObject() }
            val dir = File(applicationContext.filesDir, "clips")
            val files = dir.listFiles()?.filter { it.isFile }?.map {
                ClipSweepFile(it.name, it.length(), it.lastModified())
            } ?: emptyList()
            val doomed = ClipSweepRules.plan(files, settings, System.currentTimeMillis()).toHashSet()
            dir.listFiles()?.forEach {
                if (it.isFile && doomed.contains(it.name)) it.delete()
            }
        } catch (e: Exception) {}
        return Result.success()
    }
}
