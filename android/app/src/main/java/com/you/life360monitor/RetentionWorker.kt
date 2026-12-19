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
            val days = settings.optInt("clipRetentionDays", 90).coerceIn(1, 90)
            val cut = System.currentTimeMillis() - days * 86_400_000L
            File(applicationContext.filesDir, "clips").listFiles()?.forEach {
                if (it.isFile && it.lastModified() < cut) it.delete()
            }
        } catch (e: Exception) {}
        return Result.success()
    }
}
