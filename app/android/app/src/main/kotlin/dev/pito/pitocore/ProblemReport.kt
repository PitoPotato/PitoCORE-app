package dev.pito.pitocore

import android.app.Activity
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import kotlin.concurrent.thread

internal fun exits(context: Context, result: MethodChannel.Result) {
    thread {
        val prefs = context.getSharedPreferences("runtime", Context.MODE_PRIVATE)
        val since = prefs.getLong("exitSince", 0L)
        val now = System.currentTimeMillis()
        val entries = runCatching {
            context.getSystemService(ActivityManager::class.java)
                .getHistoricalProcessExitReasons(context.packageName, 0, 0)
                .filter { it.timestamp > since && it.timestamp <= now }
                .sortedBy { it.timestamp }.map { item ->
                    val crash = item.reason == ApplicationExitInfo.REASON_CRASH ||
                        item.reason == ApplicationExitInfo.REASON_CRASH_NATIVE
                    val trace = if (crash) runCatching {
                        item.traceInputStream?.use { stream ->
                            val buffer = ByteArray(4096)
                            val length = stream.read(buffer)
                            if (length <= 0) "" else String(buffer, 0, length, Charsets.UTF_8)
                                .lineSequence().take(8).filter { line -> line.all { it >= ' ' || it == '\t' } }
                                .joinToString("\n")
                        }
                    }.getOrNull() else null
                    mapOf("reason" to item.reason, "status" to item.status, "importance" to item.importance,
                        "time" to item.timestamp, "description" to item.description?.take(512),
                        "trace" to trace, "unexpected" to (crash || item.reason == ApplicationExitInfo.REASON_UNKNOWN))
                }
        }.onSuccess { prefs.edit().putLong("exitSince", now).apply() }.getOrDefault(emptyList())
        Handler(Looper.getMainLooper()).post {
            result.success(mapOf("model" to Build.MODEL, "os" to Build.VERSION.RELEASE, "entries" to entries))
        }
    }
}

internal class SaveReport(private val activity: Activity) {
    private var pending: Pair<MethodChannel.Result, String>? = null

    fun show(reply: MethodChannel.Result, text: String) {
        if (pending != null) return reply.error("busy", null, null)
        activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE).setType("text/plain")
            .putExtra(Intent.EXTRA_TITLE, "PitoCORE-report.txt"), 43)
        pending = reply to text
    }

    fun complete(code: Int, data: Intent?) {
        val (reply, text) = pending ?: return
        pending = null
        val uri = data?.data
        if (code != Activity.RESULT_OK || uri?.scheme != "content") return reply.success(false)
        thread {
            val ok = runCatching {
                requireNotNull(activity.contentResolver.openOutputStream(uri, "wt")).use { it.write(text.toByteArray()) }
            }.isSuccess
            activity.runOnUiThread { reply.success(ok) }
        }
    }
}
