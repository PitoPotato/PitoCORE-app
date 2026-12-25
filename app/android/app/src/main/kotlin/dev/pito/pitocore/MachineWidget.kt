package dev.pito.pitocore

import android.app.Activity
import android.app.AlarmManager
import android.app.AlertDialog
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.text.format.DateFormat
import android.util.SizeF
import android.view.View
import android.widget.RemoteViews
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.Date

private const val UPDATE = "dev.pito.pitocore.READ_WIDGET"
private const val AGE = "dev.pito.pitocore.AGE_WIDGET"
private const val JOB = 3705
private const val MAX_AGE = 300000L
private const val FLAGS = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
private const val ID = AppWidgetManager.EXTRA_APPWIDGET_ID
private val Context.store get() = getSharedPreferences("widgets", Context.MODE_PRIVATE)
private val Context.manager get() = AppWidgetManager.getInstance(this)
private val Context.provider get() = ComponentName(this, MachineWidget::class.java)
private val Context.widgets get() = manager.getAppWidgetIds(provider)
private val Context.app get() = applicationContext as PitoApplication
private fun Context.snapshot() = JSONObject(store.getString("rows", "{}") ?: "{}")
private fun Context.signal(action: String) = PendingIntent.getBroadcast(this, 0,
    Intent(this, MachineWidget::class.java).setAction(action), FLAGS)

class MachineWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        draw(context)
        schedule(context)
        context.app.readings?.run()
        if (ids.any { !context.store.contains("choice$" + it) }) {
            context.sendBroadcast(Intent(context, MachineWidget::class.java).setAction(UPDATE))
        }
    }

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) {
        draw(context)
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        val edit = context.store.edit()
        ids.forEach { edit.remove("choice$" + it) }
        edit.apply()
    }

    override fun onDisabled(context: Context) {
        context.store.edit().clear().apply()
        context.getSystemService(JobScheduler::class.java).cancel(JOB)
        context.getSystemService(AlarmManager::class.java).cancel(context.signal(AGE))
        context.app.widgetsOff()
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            UPDATE -> {
                if (!present(context)) return
                val pending = goAsync()
                draw(context, true)
                request(context.app, true) {
                    draw(context)
                    pending.finish()
                }
            }
            AGE -> draw(context)
            else -> super.onReceive(context, intent)
        }
    }

    companion object {
        fun present(context: Context) = context.widgets.isNotEmpty()

        fun pin(context: Context): Boolean = context.manager.isRequestPinAppWidgetSupported &&
            context.manager.requestPinAppWidget(context.provider, null, null)

        fun schedule(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            if (present(context) && scheduler.getPendingJob(JOB) == null) {
                scheduler.schedule(JobInfo.Builder(JOB, ComponentName(context, WidgetJob::class.java))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                    .setPeriodic(900000L).setPersisted(true).build())
            }
        }

        fun save(context: Context, rows: JSONObject) {
            if (!present(context)) return
            val previous = context.snapshot()
            // Alert frames and failed reads do not advance or discard a reading.
            rows.keys().forEach { key ->
                val incoming = rows.getJSONObject(key)
                previous.optJSONObject(key)?.let { old ->
                    old.keys().forEach { if (!incoming.has(it)) incoming.put(it, old.get(it)) }
                }
            }
            context.store.edit().putString("rows", rows.toString()).apply()
            draw(context)
        }

        fun draw(context: Context, busy: Boolean = false) {
            val ids = context.widgets
            if (ids.isEmpty()) return
            val rows = context.snapshot()
            val now = System.currentTimeMillis()
            ids.forEach { id ->
                val key = "choice$" + id
                val choice = context.store.getString(key, null) ?: if (rows.length() == 1) {
                    rows.keys().next().also { context.store.edit().putString(key, it).apply() }
                } else null
                val view = Card(context.app, id, choice, rows, now, busy)
                val layout = if (Build.VERSION.SDK_INT >= 31) {
                    RemoteViews(listOf(100 to 40, 200 to 40, 100 to 88, 200 to 88, 100 to 144, 200 to 144, 100 to 184, 200 to 184,
                        200 to 224, 200 to 264).associate { (width, height) ->
                        SizeF(width.toFloat(), height.toFloat()) to view.render(width, height)
                    })
                } else {
                    val options = context.manager.getAppWidgetOptions(id)
                    val portrait = context.resources.configuration.orientation != Configuration.ORIENTATION_LANDSCAPE
                    val width = options.getInt(if (portrait) "appWidgetMinWidth" else "appWidgetMaxWidth")
                    val height = options.getInt(if (portrait) "appWidgetMaxHeight" else "appWidgetMinHeight")
                    view.render(width, height)
                }
                context.manager.updateAppWidget(id, layout)
            }
            val due = rows.keys().asSequence().map { rows.getJSONObject(it).optLong("time") + MAX_AGE + 1 }
                .filter { it > now }.minOrNull()
            if (due != null) context.getSystemService(AlarmManager::class.java)
                .set(AlarmManager.RTC, due, context.signal(AGE))
        }
    }
}

private class Card(val app: PitoApplication, val id: Int, val choice: String?, val rows: JSONObject,
                   val now: Long, val busy: Boolean) {
    private data class Metric(val label: String, val text: String, val value: Int, val color: Int)

    private val amber = Color.rgb(255, 200, 87)
    private val red = Color.rgb(255, 107, 112)

    private fun values(row: JSONObject): List<Metric> {
        val colors = listOf(0xfff07318, 0xff4a9df0, 0xff1fae95, 0xffe0709f)
        return listOf("cpu" to "CPU", "ram" to "RAM", "disk" to "Disk", "temperature" to "Temperature")
            .mapIndexedNotNull { i, (key, label) ->
                if (row.isNull(key)) return@mapIndexedNotNull null
                val n = row.getInt(key)
                val heat = key == "temperature"
                val threshold = if (heat) 75 else 80
                val color = when {
                    old(row) || offline(row) -> Color.LTGRAY
                    n >= threshold + 10 -> red
                    n >= threshold -> amber
                    else -> colors[i].toInt()
                }
                Metric(app.text(label), n.toString() + if (heat) "°C" else "%", n, color)
            }
    }

    // A tiny strip also works on API 30, before RemoteViews could set tint lists.
    private fun bar(metric: Metric): Bitmap {
        val image = Bitmap.createBitmap(200, 6, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(image)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        if (app.text("rtl") == "1") canvas.scale(-1f, 1f, 100f, 3f)
        paint.color = metric.color
        canvas.drawRoundRect(0f, 0f, 2f * metric.value.coerceIn(0, 100), 6f, 3f, 3f, paint)
        return image
    }

    private fun old(row: JSONObject) = now - row.optLong("time") > MAX_AGE
    private fun offline(row: JSONObject) = !row.optBoolean("online")
    private fun tint(row: JSONObject) = if (old(row) || offline(row)) Color.LTGRAY else row.optInt("color", Color.WHITE)
    private fun time(row: JSONObject): String {
        val stamp = row.optLong("time")
        if (stamp <= 0) return ""
        val date = Date(stamp)
        val day = if (now - stamp > 86400000L) DateFormat.getDateFormat(app).format(date) + " " else ""
        return day + DateFormat.getTimeFormat(app).format(date)
    }

    private fun status(row: JSONObject, full: Boolean): String {
        val count = row.optInt("count", -1)
        return listOfNotNull(
            when {
                offline(row) -> app.text("No contact")
                old(row) -> app.text("Old reading")
                else -> null
            },
            when {
                count > 0 -> count.toString() + if (full) " · " + row.optString("alert") else " " + app.text("Alerts")
                count == 0 -> app.text("No alerts")
                else -> null
            }
        ).joinToString(" · ")
    }

    fun render(width: Int, height: Int): RemoteViews {
        val short = height < 144
        val rtl = app.text("rtl") == "1"
        val layout = when {
            short && width < 200 -> if (rtl) R.layout.widget_small_rtl else R.layout.widget_small
            short -> if (rtl) R.layout.widget_short_rtl else R.layout.widget_short
            else -> if (rtl) R.layout.widget_rtl else R.layout.machine_widget
        }
        return RemoteViews(app.packageName, layout).apply { bind(width, height, short) }
    }

    private fun RemoteViews.bind(width: Int, height: Int, short: Boolean) {
        val root = android.R.id.background
        val row = choice?.let { rows.optJSONObject(it) }
        val configure = PendingIntent.getActivity(app, id,
            Intent(app, WidgetChoice::class.java).putExtra(ID, id), FLAGS)
        val cells = listOf(R.id.cell0, R.id.cell1, R.id.cell2, R.id.cell3)
        val captions = listOf(R.id.label0, R.id.label1, R.id.label2, R.id.label3)
        val labels = listOf(R.id.m0, R.id.m1, R.id.m2, R.id.m3)
        val bars = listOf(R.id.bar0, R.id.bar1, R.id.bar2, R.id.bar3)
        setOnClickPendingIntent(root, configure)
        setImageViewResource(R.id.refresh, if (busy) android.R.drawable.ic_popup_sync else R.drawable.widget_refresh)
        setContentDescription(R.id.refresh, app.text(if (busy) "Refreshing…" else "Refresh"))
        setOnClickPendingIntent(R.id.refresh, app.signal(UPDATE))
        cells.forEach { setViewVisibility(it, View.GONE) }
        if (!short) setViewVisibility(R.id.others, View.GONE)
        if (row == null) {
            setTextViewText(R.id.time, "")
            val prompt = app.text(if (choice != null) "Machine removed" else "Choose a machine")
            setTextViewText(R.id.state, if (short) "" else prompt)
            setViewVisibility(R.id.symbol, View.GONE)
            setTextViewText(R.id.machine, if (short) prompt else "PitoCORE")
            setContentDescription(R.id.pill, prompt)
            setOnClickPendingIntent(R.id.pill, configure)
            return
        }
        val open = app.activityIntent(OPEN_ALERTS, choice, "overview")
        setOnClickPendingIntent(root, open)
        setTextViewText(R.id.machine, row.getString("name"))
        val color = tint(row)
        setInt(R.id.wash, "setColorFilter", color)
        setInt(R.id.dot, "setColorFilter", color)
        setTextColor(R.id.machine, color)
        setTextViewText(R.id.time, time(row))
        val count = row.optInt("count", -1)
        val muted = old(row) || offline(row)
        val warning = count > 0 || muted
        val state = when {
            busy -> app.text("Refreshing…")
            !short -> status(row, true)
            muted -> if (offline(row)) app.text("No contact") else app.text("Old reading")
            count > 0 -> count.toString()
            else -> ""
        }
        setTextViewText(R.id.state, state)
        setViewVisibility(R.id.state, if (state.isEmpty()) View.GONE else View.VISIBLE)
        setViewVisibility(R.id.symbol, if (count < 0 && !muted || busy) View.GONE else View.VISIBLE)
        setImageViewResource(R.id.symbol, if (warning) R.drawable.widget_warning else R.drawable.widget_check)
        setInt(R.id.badge, "setBackgroundResource", if (warning) R.drawable.widget_alert else R.drawable.widget_ok)
        setOnClickPendingIntent(R.id.time, configure)
        setContentDescription(R.id.time, time(row) + " · " + app.text("Choose a machine"))
        setContentDescription(R.id.pill, if (busy) state else status(row, true))
        setTextColor(R.id.state, if (muted) Color.LTGRAY else if (warning) amber else 0xff95e3c9.toInt())
        setOnClickPendingIntent(R.id.pill, if (row.isNull("alertId")) open
            else app.activityIntent(OPEN_ALERTS, choice, "alerts:" + row.getInt("alertId")))
        val metrics = values(row)
        setContentDescription(R.id.machine, listOf(row.getString("name"), time(row),
            metrics.joinToString(", ") { it.label + " " + it.text }).joinToString(", "))
        metrics.take(if (width >= 200) 4 else 2).forEachIndexed { i, metric ->
            setViewVisibility(cells[i], View.VISIBLE)
            setTextViewText(captions[i], metric.label)
            setTextViewText(labels[i], metric.text)
            setTextColor(labels[i], metric.color)
            setImageViewBitmap(bars[i], bar(metric))
        }
        // Launchers reuse the views, so every size sets its own padding.
        fun pad(view: Int, side: Int, top: Int, bottom: Int) {
            val scale = app.resources.displayMetrics.density
            setViewPadding(view, (side * scale).toInt(), (top * scale).toInt(), (side * scale).toInt(), (bottom * scale).toInt())
        }
        if (short) {
            val roomy = height >= 88
            setViewVisibility(R.id.wash, if (roomy) View.GONE else View.VISIBLE)
            if (roomy) pad(root, 12, 6, 12) else pad(root, 0, 0, 0)
        } else {
            val roomy = height >= 184
            pad(R.id.content, 12, if (roomy) 4 else 0, if (roomy) 8 else 2)
            cells.forEach { pad(it, 10, if (roomy) 6 else 0, if (roomy) 8 else 0) }
        }
        val lines = if (width < 200) 0 else ((height - 144) / 40).coerceIn(0, 3)
        if (lines > 0 && rows.length() > 1) {
            setViewVisibility(R.id.others, View.VISIBLE)
            val others = rows.keys().asSequence().filter { it != choice }.take(lines).toList()
            listOf(R.id.other0, R.id.other1, R.id.other2).forEachIndexed { index, view ->
                val other = others.getOrNull(index)
                setViewVisibility(view, if (other != null) View.VISIBLE else View.GONE)
                if (other != null) {
                    val r = rows.getJSONObject(other)
                    val line = listOf(r.getString("name"), status(r, false), time(r),
                        values(r).take(2).joinToString("  ") { it.label + " " + it.text }).filter { it.isNotBlank() }.joinToString(" · ")
                    setTextViewText(view, line)
                    setContentDescription(view, line)
                    setTextColor(view, tint(r))
                    setOnClickPendingIntent(view, app.activityIntent(OPEN_ALERTS, other, "overview"))
                }
            }
        }
    }
}

class WidgetChoice : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setResult(RESULT_CANCELED)
        val id = intent.getIntExtra(ID, AppWidgetManager.INVALID_APPWIDGET_ID)
        if (manager.getAppWidgetInfo(id)?.provider != provider) return finish()
        val list = runCatching { JSONObject(File(filesDir, "app.json").readText()).getJSONArray("machines") }.getOrNull()
        val choices = (0 until (list?.length() ?: 0)).map { list!!.getJSONObject(it) }
        fun choose(index: Int) {
            store.edit().putString("choice$" + id, choices[index].getString("id")).apply()
            MachineWidget.schedule(this)
            MachineWidget.draw(this)
            sendBroadcast(Intent(this, MachineWidget::class.java).setAction(UPDATE))
            setResult(RESULT_OK, Intent().putExtra(ID, id))
            finish()
        }
        if (choices.size == 1) return choose(0)
        val dialog = AlertDialog.Builder(this).setTitle(app.text("Choose a machine")).setOnCancelListener { finish() }
        if (choices.isEmpty()) {
            dialog.setMessage(app.text("Open PitoCORE to pair a machine")).setPositiveButton("PitoCORE") { _, _ ->
                startActivity(Intent(this, MainActivity::class.java))
                finish()
            }
        } else dialog.setItems(choices.map { it.getString("name") }.toTypedArray()) { _, index -> choose(index) }
        dialog.show().window?.decorView?.layoutDirection = if (app.text("rtl") == "1") 1 else 0
    }
}

// Only a request for data enters Flutter. Drawing and resizing never start the engine.
private fun request(app: PitoApplication, force: Boolean, done: () -> Unit) {
    val main = Handler(Looper.getMainLooper())
    var finished = false
    val finish = Runnable { if (!finished) { finished = true; done() } }
    main.postDelayed(finish, 8500)
    app.event(mapOf("type" to "widget", "on" to true, "force" to force), object : MethodChannel.Result {
        override fun success(result: Any?) = finish.run()
        override fun error(code: String, message: String?, details: Any?) = finish.run()
        override fun notImplemented() = finish.run()
    })
}

class WidgetJob : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        if (!MachineWidget.present(this) || app.connected) return false
        request(app, false) { jobFinished(params, false) }
        return true
    }
    override fun onStopJob(params: JobParameters) = false
}

internal class ScreenReadings(private val app: PitoApplication) : BroadcastReceiver(), Runnable {
    private val main = Handler(Looper.getMainLooper())
    private var started = false

    fun start() {
        if (started) return
        started = true
        app.registerReceiver(this, IntentFilter(Intent.ACTION_SCREEN_ON).apply { addAction(Intent.ACTION_SCREEN_OFF) })
        run()
    }

    override fun run() {
        main.removeCallbacks(this)
        if (started && app.getSystemService(PowerManager::class.java).isInteractive && MachineWidget.present(app)) {
            request(app, false) {}
            main.postDelayed(this, 60000)
        }
    }

    override fun onReceive(context: Context, intent: Intent) = run()

    fun pause() = main.removeCallbacks(this)

    fun stop() {
        if (started) app.unregisterReceiver(this)
        started = false
        main.removeCallbacks(this)
    }
}
