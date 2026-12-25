package dev.pito.pitocore

import android.app.Activity
import android.app.AlarmManager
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
import android.graphics.Bitmap
import android.graphics.RectF
import android.net.Uri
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
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.Date
import java.util.UUID
import kotlin.concurrent.thread
import kotlin.math.roundToInt
import kotlin.math.sqrt

private const val UPDATE = "dev.pito.pitocore.READ_WIDGET"
private const val AGE = "dev.pito.pitocore.AGE_WIDGET"
private const val PINNED = "dev.pito.pitocore.WIDGET_PINNED"
internal const val EDIT_WIDGET = "dev.pito.pitocore.EDIT_WIDGET"
private const val JOB = 3705
private const val MAX_AGE = 300000L
private const val FLAGS = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
private const val ID = AppWidgetManager.EXTRA_APPWIDGET_ID

private enum class Size(val key: String, val width: Float, val height: Float, val provider: Class<out MachineWidget>) {
    SMALL("small", 140f, 72f, SmallWidget::class.java),
    WIDE("wide", 300f, 72f, WideWidget::class.java),
    SQUARE("square", 140f, 168f, SquareWidget::class.java),
    LARGE("large", 300f, 168f, MachineWidget::class.java)
}

private val Context.store get() = getSharedPreferences("widgets", Context.MODE_PRIVATE)
private val Context.manager get() = AppWidgetManager.getInstance(this)
private val Context.widgets get() = Size.entries.flatMap { manager.getAppWidgetIds(ComponentName(this, it.provider)).asList() }
private val Context.app get() = applicationContext as PitoApplication
private fun Context.snapshot() = JSONObject(store.getString("rows", "{}") ?: "{}")
private fun Context.size(id: Int): Size? = manager.getAppWidgetInfo(id)?.provider?.let { provider ->
    Size.entries.firstOrNull { ComponentName(this, it.provider) == provider }
}
private fun Context.signal(action: String) = PendingIntent.getBroadcast(this, 0,
    Intent(this, MachineWidget::class.java).setAction(action), FLAGS)
private fun JSONObject.fields() = keys().asSequence().associateWith { opt(it) }
private fun WidgetSelection.look() = Look(kind, metric, style)
private fun choiceKey(id: Int) = "widget$" + id
private fun legacyKey(id: Int) = "choice$" + id

private fun Context.onlyMachine(rows: JSONObject): String? {
    if (rows.length() > 0) return rows.keys().asSequence().singleOrNull()
    // A launcher may add the first widget before the Dart feed has saved anything.
    val machines = runCatching { JSONObject(File(filesDir, "app.json").readText()).getJSONArray("machines") }.getOrNull()
    return if (machines?.length() == 1) machines.getJSONObject(0).getString("id") else null
}

private fun Context.saveChoice(id: Int, choice: WidgetSelection) {
    store.edit().remove(legacyKey(id)).putString(choiceKey(id), JSONObject(choice.fields()).toString()).apply()
}

private fun Context.choice(id: Int, rows: JSONObject): WidgetSelection {
    val fields = store.getString(choiceKey(id), null)?.let { JSONObject(it).fields() }
    val old = store.getString(legacyKey(id), null)
    val choice = WidgetSelection.read(fields, old,
        if (fields?.get("machine") is String || old != null) null else onlyMachine(rows))
    if (fields == null || (choice.machine != null && fields["machine"] != choice.machine)) saveChoice(id, choice)
    return choice
}

@Suppress("DEPRECATION")
private fun dimensions(options: Bundle, size: Size): List<SizeF> {
    if (Build.VERSION.SDK_INT >= 31) {
        return options.getParcelableArrayList<SizeF>(AppWidgetManager.OPTION_APPWIDGET_SIZES).orEmpty()
            .filter { it.width.isFinite() && it.height.isFinite() && it.width > 0 && it.height > 0 }
            .distinct().take(16).ifEmpty { listOf(SizeF(size.width, size.height)) }
    }
    fun dimension(key: String, fallback: Float) = options.getInt(key).takeIf { it > 0 }?.toFloat() ?: fallback
    return listOf(
        SizeF(dimension(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, size.width),
            dimension(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, size.height)),
        SizeF(dimension(AppWidgetManager.OPTION_APPWIDGET_MAX_WIDTH, size.width),
            dimension(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, size.height))
    ).distinct()
}

open class MachineWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val newWidget = ids.any { !context.store.contains(choiceKey(it)) && !context.store.contains(legacyKey(it)) }
        draw(context)
        schedule(context)
        context.app.readings?.run()
        // Read once on setup through the same request as an explicit refresh.
        if (newWidget && context.app.readings == null) context.refreshWidget()
    }

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) {
        draw(context, changedId = id, options = options)
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        val edit = context.store.edit()
        ids.forEach { edit.remove(choiceKey(it)).remove(legacyKey(it)) }
        edit.apply()
        context.app.widgetHistoryChanged()
    }

    override fun onDisabled(context: Context) {
        if (present(context)) return
        context.store.edit().clear().apply()
        context.getSystemService(JobScheduler::class.java).cancel(JOB)
        context.getSystemService(AlarmManager::class.java).cancel(context.signal(AGE))
        context.app.widgetsOff()
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            PINNED -> {
                val id = intent.getIntExtra(ID, AppWidgetManager.INVALID_APPWIDGET_ID)
                val size = context.size(id) ?: return
                if (size.key != intent.getStringExtra("size")) return
                val fields = intent.getStringExtra("choice") ?: return
                context.saveChoice(id, WidgetSelection.read(JSONObject(fields).fields()))
                draw(context)
                schedule(context)
                context.refreshWidget()
            }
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

        fun pin(context: Context, fields: Map<String, *>): Boolean {
            if (!context.manager.isRequestPinAppWidgetSupported) return false
            val size = Size.entries.firstOrNull { it.key == fields["size"] } ?: Size.LARGE
            val callback = Intent(context, MachineWidget::class.java).setAction(PINNED)
                .setData(Uri.parse("pito-widget:" + UUID.randomUUID()))
                .putExtra("size", size.key)
                .putExtra("choice", JSONObject(WidgetSelection.read(fields).fields()).toString())
            // Android fills in the id only after the launcher accepts the pin.
            val confirm = PendingIntent.getBroadcast(context, 0, callback,
                PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_MUTABLE)
            return context.manager.requestPinAppWidget(ComponentName(context, size.provider), null, confirm)
        }

        fun configure(context: Context, id: Int): Map<String, Any?>? {
            val size = context.size(id) ?: return null
            return context.choice(id, context.snapshot()).fields() + mapOf("type" to "widgetSettings", "id" to id, "size" to size.key)
        }

        fun saveChoice(context: Context, fields: Map<String, *>): Boolean {
            val id = fields["id"] as? Int ?: return false
            if (context.size(id) == null) return false
            context.saveChoice(id, WidgetSelection.read(fields))
            draw(context)
            context.refreshWidget()
            return true
        }

        fun preview(context: Context, fields: Map<String, *>, result: MethodChannel.Result) {
            val size = Size.entries.firstOrNull { it.key == fields["size"] } ?: Size.LARGE
            val width = (fields["width"] as? Number)?.toInt() ?: size.width.toInt()
            val height = (fields["height"] as? Number)?.toInt() ?: size.height.toInt()
            val choice = WidgetSelection.read(fields)
            val saved = choice.machine?.let { context.snapshot().optJSONObject(it) }
            val row = (fields["row"] as? Map<*, *>)?.let { incoming ->
                JSONObject(incoming).apply { saved?.let { old ->
                    old.keys().forEach { if (!has(it)) put(it, old.get(it)) }
                } }
            } ?: saved
            val app = context.app
            val main = Handler(Looper.getMainLooper())
            thread {
                try {
                    val image = WidgetArt(app, app::text).paint(choice.look(), row, prompt(app, choice),
                        width, height, System.currentTimeMillis(), false)
                    val bytes = ByteArrayOutputStream().use { out ->
                        try {
                            check(image.compress(Bitmap.CompressFormat.PNG, 100, out))
                            out.toByteArray()
                        } finally {
                            image.recycle()
                        }
                    }
                    main.post { result.success(bytes) }
                } catch (error: Exception) {
                    main.post { result.error("failed", error.javaClass.simpleName, null) }
                }
            }
        }

        fun history(context: Context): Map<String, List<String>> {
            val rows = context.snapshot()
            val needed = mutableMapOf<String, MutableSet<String>>()
            for (id in context.widgets) {
                val size = context.size(id) ?: continue
                val choice = context.choice(id, rows)
                val machine = choice.machine ?: continue
                val row = rows.optJSONObject(machine)
                val metric = when {
                    choice.kind == "overview" && choice.style == "pulse" ->
                        WidgetSelection.metrics.firstOrNull { row != null && !row.isNull(it) }
                    choice.kind == "metric" && (choice.style == "pulse" ||
                        dimensions(context.manager.getAppWidgetOptions(id), size).any { it.width >= 250 }) -> choice.metric
                    else -> null
                } ?: continue
                needed.getOrPut(machine) { mutableSetOf() }.add(metric)
            }
            return needed.mapValues { it.value.sorted() }
        }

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

        fun draw(context: Context, busy: Boolean = false, changedId: Int? = null, options: Bundle? = null) {
            val ids = context.widgets
            if (ids.isEmpty()) return
            val rows = context.snapshot()
            val now = System.currentTimeMillis()
            val app = context.app
            val art = WidgetArt(app, app::text)
            val screen = app.resources.displayMetrics
            for (id in ids) {
                val size = context.size(id) ?: continue
                val sizes = dimensions(if (id == changedId && options != null) options else context.manager.getAppWidgetOptions(id), size)
                val choice = context.choice(id, rows)
                val row = choice.machine?.let { rows.optJSONObject(it) }
                // Four bytes per pixel. Use one screen's pixels in total, within the
                // system's one-and-a-half-screen bitmap allowance across all variants.
                val budget = (screen.widthPixels.toLong() * screen.heightPixels / sizes.size).coerceAtLeast(1)
                val views = sizes.associateWith { bounds -> render(app, art, id, choice, row, bounds, now, busy, budget) }
                val layout = when {
                    views.size == 1 -> views.values.first()
                    Build.VERSION.SDK_INT >= 31 -> RemoteViews(views)
                    else -> RemoteViews(views.values.last(), views.values.first())
                }
                context.manager.updateAppWidget(id, layout)
            }
            val due = rows.keys().asSequence().map { rows.getJSONObject(it).optLong("time") + MAX_AGE + 1 }
                .filter { it > now }.minOrNull()
            if (due != null) context.getSystemService(AlarmManager::class.java)
                .set(AlarmManager.RTC, due, context.signal(AGE))
            app.widgetHistoryChanged()
        }
    }
}

class SmallWidget : MachineWidget()
class WideWidget : MachineWidget()
class SquareWidget : MachineWidget()

private fun prompt(app: PitoApplication, choice: WidgetSelection) =
    app.text(if (choice.machine != null) "Machine removed" else "Choose a machine")

private fun render(app: PitoApplication, art: WidgetArt, id: Int, choice: WidgetSelection, row: JSONObject?,
                   bounds: SizeF, now: Long, busy: Boolean, budget: Long): RemoteViews {
    val width = bounds.width.roundToInt().coerceIn(60, 900)
    val height = bounds.height.roundToInt().coerceIn(40, 900)
    val look = choice.look()
    val full = art.paint(look, row, prompt(app, choice), width, height, now, busy)
    val pixels = full.width.toLong() * full.height
    val image = if (pixels <= budget) full else {
        val ratio = sqrt(budget.toDouble() / pixels)
        Bitmap.createScaledBitmap(full, (full.width * ratio).toInt().coerceAtLeast(1),
            (full.height * ratio).toInt().coerceAtLeast(1), true).also { if (it !== full) full.recycle() }
    }
    val configure = PendingIntent.getActivity(app, id,
        Intent(app, MainActivity::class.java).setAction(EDIT_WIDGET).putExtra(ID, id)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP), FLAGS)
    val primary = if (row == null) configure else app.activityIntent(OPEN_ALERTS, choice.machine, "overview")
    return RemoteViews(app.packageName, R.layout.machine_widget).apply {
        setImageViewBitmap(R.id.card, image)
        setOnClickPendingIntent(R.id.card, primary)
        setContentDescription(R.id.card, describe(app, row, choice, now))

        fun hit(wrapper: Int, view: Int, rect: RectF?, action: PendingIntent, label: String) {
            setViewVisibility(wrapper, if (rect == null) View.GONE else View.VISIBLE)
            if (rect == null) return
            val rtl = app.text("rtl") == "1"
            val left = if (rtl) width - rect.right else rect.left
            val right = if (rtl) rect.left else width - rect.right
            val density = app.resources.displayMetrics.density
            fun x(dp: Float) = (dp.coerceAtLeast(0f) * bounds.width / width * density).roundToInt()
            fun y(dp: Float) = (dp.coerceAtLeast(0f) * bounds.height / height * density).roundToInt()
            setViewPadding(wrapper, x(left), y(rect.top), x(right), y(height - rect.bottom))
            setOnClickPendingIntent(view, action)
            setContentDescription(view, label)
        }
        val alert = row?.optLong("alertId", -1)?.takeIf { it >= 0 }?.let {
            app.activityIntent(OPEN_ALERTS, choice.machine, "alerts:$it")
        } ?: primary
        hit(R.id.alert_area, R.id.widget_alert, art.alert(look, row, width, height), alert,
            alertTitles(row, choice).takeIf { it.isNotBlank() } ?: app.text("Alerts"))
        hit(R.id.refresh_area, R.id.widget_refresh, art.refresh(width, height), app.signal(UPDATE),
            app.text(if (busy) "Refreshing…" else "Refresh"))
    }
}

private fun alertTitles(row: JSONObject?, choice: WidgetSelection): String {
    if (row == null) return ""
    val titles = row.optJSONArray("alerts")
    if (choice.kind != "alerts" || choice.style != "list" || titles == null) return row.optString("alert")
    return (0 until titles.length()).mapNotNull {
        titles.optJSONObject(it)?.optString("title")?.takeIf(String::isNotBlank)
    }.joinToString(" · ")
}

private fun describe(app: PitoApplication, row: JSONObject?, choice: WidgetSelection, now: Long): String {
    if (row == null) return prompt(app, choice)
    val labels = listOf("CPU", "RAM", "Disk", "Temperature")
    val values = WidgetSelection.metrics.zip(labels).mapNotNull { (key, label) ->
        if (row.isNull(key) || choice.kind == "alerts" || choice.kind == "metric" && key != choice.metric) null
        else app.text(label) + " " + row.getInt(key) + if (key == "temperature") "°C" else "%"
    }
    val time = row.optLong("time").takeIf { it > 0 }?.let { DateFormat.getTimeFormat(app).format(Date(it)) }
    val count = row.optInt("count", -1)
    return (listOf(row.optString("name")) + values + listOfNotNull(
        time,
        app.text("No contact").takeIf { !row.optBoolean("online") },
        app.text("Old reading").takeIf { row.optBoolean("online") && now - row.optLong("time") > MAX_AGE },
        ("$count " + app.text("Alerts")).takeIf { count > 0 },
        alertTitles(row, choice).takeIf { count > 0 && it.isNotBlank() },
        app.text("No alerts").takeIf { count == 0 }
    )).joinToString(" · ")
}

private fun Context.refreshWidget() = sendBroadcast(Intent(this, MachineWidget::class.java).setAction(UPDATE))

/** Accept the launcher binding before opening the regular app editor. */
class WidgetConfig : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val id = intent.getIntExtra(ID, AppWidgetManager.INVALID_APPWIDGET_ID)
        val reply = Intent().putExtra(ID, id)
        setResult(RESULT_CANCELED, reply)
        if (size(id) == null) return finish()
        val existing = store.contains(choiceKey(id)) || store.contains(legacyKey(id))
        val choice = choice(id, snapshot())
        MachineWidget.schedule(this)
        MachineWidget.draw(this)
        setResult(RESULT_OK, reply)
        if (!existing) refreshWidget()
        if (existing || choice.machine == null) {
            startActivity(Intent(this, MainActivity::class.java).setAction(EDIT_WIDGET).putExtra(ID, id)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        }
        finish()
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
