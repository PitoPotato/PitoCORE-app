package dev.pito.pitocore

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.widget.Toast
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyFactory
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import org.json.JSONObject
import kotlin.concurrent.thread

private const val ENGINE = "pito"
private const val CONNECTION = "connection"
private const val ALERTS = "warnings_v2"
private const val EVENTS = "events_v2"
private const val CONNECTION_JOB = 18
private const val APPROVALS = "approvals"
internal const val REVIEW = "dev.pito.pitocore.REVIEW"
internal const val OPEN_ALERTS = "dev.pito.pitocore.ALERTS"
internal const val SHARED_KEY_SECONDS = 30
private const val DENY = "dev.pito.pitocore.DENY"
private const val STOP = "dev.pito.pitocore.STOP"
private const val INSTALL = "dev.pito.pitocore.INSTALL"
private const val CONNECTION_ID = 1
private const val ITEM_ID = 2

internal class MissingKey : Exception()

internal fun signer(name: String): Signature {
    val key = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.getKey(name, null) as? PrivateKey
        ?: throw MissingKey()
    return Signature.getInstance("SHA256withECDSA").apply { initSign(key) }
}

class PitoApplication : Application() {
    private val main = Handler(Looper.getMainLooper())
    private val manager get() = getSystemService(NotificationManager::class.java)
    private val prefs get() = getSharedPreferences("runtime", MODE_PRIVATE)
    private val posted get() = getSharedPreferences("notifications", MODE_PRIVATE)
    private var words = JSONObject()
    internal fun text(english: String) = words.optString(english, english)
    private var ready = false
    private val pending = mutableListOf<Pair<Map<String, Any?>, MethodChannel.Result?>>()
    private lateinit var channel: MethodChannel
    internal var activity: MainActivity? = null
    internal var initialLink: String? = null
    internal var connected = false
    internal var readings: ScreenReadings? = null
    private var widgetHistory = emptyMap<String, List<String>>()
    internal fun widgetHistoryChanged() {
        if (!ready) return
        val needed = MachineWidget.history(this)
        if (widgetHistory == needed) return
        widgetHistory = needed
        event(mapOf("type" to "widgetHistory", "metrics" to needed))
    }

    internal fun widgetsOff() {
        readings?.pause()
        widgetHistory = emptyMap()
        if (ready) event(mapOf("type" to "widget", "on" to false))
    }
    private var sharedKeyUntil = 0L

    internal fun authorizeSharedKey() {
        sharedKeyUntil = SystemClock.elapsedRealtime() + SHARED_KEY_SECONDS * 1000L
    }

    override fun onCreate() {
        super.onCreate()
        manager.deleteNotificationChannel("alerts")
        words = JSONObject(prefs.getString("language_words", "{}") ?: "{}")
        updateChannelNames()
        getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    main.post { if (::channel.isInitialized && ready) event(mapOf("type" to "network")) }
                }
            },
        )
    }

    private fun updateChannelNames() {
        manager.createNotificationChannels(listOf(
            NotificationChannel(APPROVALS, text("Approval requests"), NotificationManager.IMPORTANCE_HIGH),
            NotificationChannel(ALERTS, text("Warnings and errors"), NotificationManager.IMPORTANCE_HIGH),
            NotificationChannel(EVENTS, text("Events and reports"), NotificationManager.IMPORTANCE_DEFAULT),
            NotificationChannel(CONNECTION, text("Background connection"), NotificationManager.IMPORTANCE_MIN).apply {
                setShowBadge(false)
                setSound(null, null)
            },
        ))
    }

    internal fun engine(): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE)?.let { return it }
        val engine = FlutterEngine(this)
        cache.put(ENGINE, engine)
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "pitocore/device")
        channel.setMethodCallHandler { call, result ->
            try {
                handle(call, result)
            } catch (error: MissingKey) {
                result.error("key_missing", "The key is gone", null)
            } catch (error: Exception) {
                result.error("failed", error.javaClass.simpleName, null)
            }
        }
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return engine
    }

    internal fun link(value: String) {
        if (ready) channel.invokeMethod("link", value) else initialLink = value
    }

    internal fun event(event: Map<String, Any?>, reply: MethodChannel.Result? = null) {
        engine()
        if (ready) channel.invokeMethod("runtime", event, reply) else pending.add(event to reply)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasWidgets" -> result.success(MachineWidget.present(this))
            "exits" -> exits(this, result)
            "pinWidget" -> result.success(MachineWidget.pin(this, call.arguments as Map<String, *>))
            "widgetPreview" -> MachineWidget.preview(this, call.arguments as Map<String, *>, result)
            "widgetSave" -> result.success(MachineWidget.saveChoice(this, call.arguments as Map<String, *>))
            "widgetHistory" -> result.success(MachineWidget.history(this))
            "widgetData" -> {
                MachineWidget.save(this, JSONObject(call.arguments as String))
                result.success(null)
            }
            "info" -> result.success(mapOf("dir" to filesDir.path, "cache" to cacheDir.path,
                "name" to (Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL)))
            "link" -> result.success(initialLink).also { initialLink = null }
            "setLanguage" -> {
                words = JSONObject(call.arguments as Map<*, *>)
                prefs.edit().putString("language_words", words.toString()).apply()
                MachineWidget.draw(this)
                updateChannelNames()
                if (enabled() && manager.activeNotifications.any { it.id == CONNECTION_ID && it.tag == null }) {
                    manager.notify(CONNECTION_ID, connectionNotification())
                }
                result.success(null)
            }
            "notificationReady" -> {
                ready = true
                for ((event, reply) in pending) channel.invokeMethod("runtime", event, reply)
                pending.clear()
                widgetHistoryChanged()
                result.success(null)
            }
            "publicKey" -> {
                val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                result.success(keys.getCertificate(call.argument<String>("name")!!)?.publicKey?.encoded)
            }
            "backgroundEnabled" -> result.success(enabled())
            "notificationStatus" -> result.success(mapOf(
                "decided" to prefs.contains("background"),
                "permission" to canNotify(),
                "unrestricted" to getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName),
                "xiaomi" to (Build.MANUFACTURER.equals("Xiaomi", true) ||
                    Build.BRAND.lowercase() in setOf("xiaomi", "redmi", "poco")),
                "blocked" to manager.notificationChannels.filter {
                    it.importance == NotificationManager.IMPORTANCE_NONE
                }.associate { it.id to it.name.toString() },
            ))
            "notificationSettings" -> {
                val host = activity ?: return result.error("cancelled", null, null)
                val setting = call.arguments as String
                val screen = when (setting) {
                    "permission" -> Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    "autostart" -> Intent().setClassName("com.miui.securitycenter",
                        "com.miui.permcenter.autostart.AutoStartManagementActivity")
                    else -> Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, setting)
                }
                try {
                    host.startActivity(screen)
                } catch (_: RuntimeException) {
                    host.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
                }
                result.success(null)
            }
            "setBackground" -> {
                if (call.argument<Boolean>("on") != true) {
                    disable()
                    result.success(null)
                } else if (canNotify()) {
                    enable()
                    result.success(null)
                } else {
                    (activity ?: return result.error("notification_permission", null, null)).askNotifications(result)
                }
            }
            "sign" -> if (call.argument<String>("reason") == null) {
                val name = call.argument<String>("name")!!
                // Older shared keys can have a longer Keystore authorization.
                if (name.startsWith("identity-") && name.endsWith(".unlock") && SystemClock.elapsedRealtime() >= sharedKeyUntil) {
                    return result.error("locked", null, null)
                }
                val signature = signer(name)
                signature.update(call.argument<ByteArray>("data")!!)
                result.success(signature.sign())
            } else {
                (activity ?: return result.error("cancelled", null, null)).handle(call, result)
            }
            "notify" -> {
                notice(call.argument<String>("title")!!, call.argument<String>("text")!!,
                    call.argument<String>("machine"), call.argument<String>("place"))
                result.success(null)
            }
            "syncNotifications" -> {
                sync(call.argument<String>("machine")!!, call.argument<List<Map<String, Any?>>>("items")!!)
                result.success(null)
            }
            "verifyRelease" -> {
                val data = call.argument<ByteArray>("data")!!
                val key = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(call.argument<ByteArray>("key")!!))
                val signature = Signature.getInstance("SHA256withECDSA").apply { initVerify(key) }
                signature.update(data)
                result.success(signature.verify(call.argument<ByteArray>("signature")!!))
            }
            "installAndroid" -> {
                val host = activity ?: return result.error("cancelled", null, null)
                if (!packageManager.canRequestPackageInstalls()) {
                    host.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                    result.error("install_permission", null, null)
                } else {
                    val path = call.argument<String>("path")!!
                    thread {
                        try {
                            install(File(path))
                            main.post { result.success(null) }
                        } catch (_: Exception) {
                            main.post { result.error("install_failed", null, null) }
                        }
                    }
                }
            }
            "batterySettings" -> {
                val host = activity ?: return result.error("cancelled", null, null)
                host.startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName")))
                result.success(null)
            }
            else -> (activity ?: return result.error("cancelled", null, null)).handle(call, result)
        }
    }

    internal fun canNotify() = manager.areNotificationsEnabled()

    internal fun enabled() = prefs.getBoolean("background", false)

    internal fun enable() {
        prefs.edit().putBoolean("background", true).commit()
        val jobs = getSystemService(JobScheduler::class.java)
        if (jobs.getPendingJob(CONNECTION_JOB) == null) {
            jobs.schedule(JobInfo.Builder(CONNECTION_JOB, ComponentName(this, ConnectionJob::class.java))
                .setPeriodic(15 * 60 * 1000L).setPersisted(true).build())
        }
        reconnect()
    }

    internal fun reconnect() {
        if (connected || !enabled() || !canNotify()) return
        try {
            startForegroundService(Intent(this, ConnectionService::class.java))
        } catch (_: IllegalStateException) {
            // Android may forbid a foreground start until the next user interaction.
        } catch (_: SecurityException) {
            // Keep the job scheduled if the system temporarily restricts the app.
        }
    }

    internal fun disable() {
        prefs.edit().putBoolean("background", false).commit()
        getSystemService(JobScheduler::class.java).cancel(CONNECTION_JOB)
        stopService(Intent(this, ConnectionService::class.java))
        if (::channel.isInitialized) event(mapOf("type" to "background", "on" to false))
    }

    internal fun activityIntent(action: String? = null, machine: String? = null, request: String? = null): PendingIntent {
        val intent = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        if (action != null) intent.action = action
        if (machine != null && request != null) intent.data = Uri.Builder().scheme("pito-notice").appendPath(machine).appendPath(request).build()
        return PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    private fun receiverIntent(action: String, machine: String? = null, request: String? = null): PendingIntent {
        val intent = Intent(this, RuntimeReceiver::class.java).setAction(action)
        if (machine != null && request != null) intent.data = Uri.Builder().scheme("pito-notice").appendPath(machine).appendPath(request).build()
        return PendingIntent.getBroadcast(this, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    internal fun connectionNotification(): Notification = Notification.Builder(this, CONNECTION)
        .setSmallIcon(R.drawable.ic_status).setContentTitle(text("PitoCORE is connecting")).setOngoing(true)
        .setOnlyAlertOnce(true).setContentIntent(activityIntent())
        .addAction(Notification.Action.Builder(null, text("Turn off"), receiverIntent(STOP)).build()).build()

    /** Something the app itself noticed. While it is on screen, its own alert list says it. */
    private fun notice(title: String, text: String, machine: String?, place: String?) {
        if (!canNotify() || (activity?.visible == true && place?.startsWith("ai:") != true)) return
        manager.notify("app/$machine/$place/$title/$text", ITEM_ID, Notification.Builder(this, ALERTS)
            .setSmallIcon(R.drawable.ic_status).setContentTitle(title).setContentText(text)
            .setContentIntent(activityIntent(OPEN_ALERTS, machine, place)).setAutoCancel(true).build())
    }

    private fun sync(machine: String, items: List<Map<String, Any?>>) {
        if (!canNotify()) return
        val prefix = "$machine/"
        val previous = posted.all.filterKeys { it.startsWith(prefix) }
        val edit = posted.edit()
        val remaining = previous.keys.toMutableSet()
        for (item in items) {
            val id = item["id"] as? String ?: continue
            val tag = prefix + id
            remaining.remove(tag)
            if (item["keep"] == true) continue
            val data = JSONObject(item).toString()
            if (previous[tag] == data) continue
            val request = item["request"] as? String
            val channelId = if (request != null) APPROVALS else if (item["high"] == true) ALERTS else EVENTS
            val builder = Notification.Builder(this, channelId)
                .setSmallIcon(R.drawable.ic_status).setContentTitle(item["title"] as? String)
                .setContentText(item["text"] as? String).setOnlyAlertOnce(true)
            if (request == null) {
                builder.setContentIntent(activityIntent(OPEN_ALERTS, machine, item["place"] as? String))
                    .setStyle(Notification.BigTextStyle().bigText(item["text"] as? String)).setAutoCancel(true)
            } else {
                val review = activityIntent(REVIEW, machine, request)
                val public = Notification.Builder(this, APPROVALS).setSmallIcon(R.drawable.ic_status)
                    .setContentTitle(item["public"] as? String).setContentIntent(review)
                if (item["deny"] == true) {
                    val deny = Notification.Action.Builder(null, text("Deny"), receiverIntent(DENY, machine, request)).build()
                    builder.addAction(deny)
                    public.addAction(deny)
                }
                val allow = Notification.Action.Builder(null, text("Allow"), review).build()
                builder.setVisibility(Notification.VISIBILITY_PRIVATE).setPublicVersion(public.addAction(allow).build())
                    .setContentIntent(review).addAction(allow)
            }
            if (item["once"] == true) {
                // A recovery replaces the active warning on the event channel.
                if (tag in previous) manager.cancel(tag, ITEM_ID)
                edit.remove(tag)
            } else {
                edit.putString(tag, data)
            }
            manager.notify(tag, ITEM_ID, builder.build())
        }
        for (tag in remaining) {
            manager.cancel(tag, ITEM_ID)
            edit.remove(tag)
        }
        edit.apply()
    }

    @Suppress("DEPRECATION")
    private fun install(file: File) {
        require(file.canonicalFile.toPath().startsWith(cacheDir.canonicalFile.toPath()) && file.isFile)
        val candidate = packageManager.getPackageArchiveInfo(file.path, 0) ?: error("Invalid APK")
        require(candidate.packageName == packageName &&
            candidate.longVersionCode > packageManager.getPackageInfo(packageName, 0).longVersionCode)
        val installer = packageManager.packageInstaller
        val id = installer.createSession(PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(packageName)
            if (Build.VERSION.SDK_INT >= 31) setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
        })
        try {
            installer.openSession(id).use { session ->
                session.openWrite("base.apk", 0, file.length()).use { out ->
                    file.inputStream().use { it.copyTo(out) }
                    session.fsync(out)
                }
                val callback = PendingIntent.getBroadcast(this, id,
                    Intent(this, RuntimeReceiver::class.java).setAction(INSTALL),
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE)
                session.commit(callback.intentSender)
            }
        } catch (error: Exception) {
            installer.abandonSession(id)
            throw error
        }
    }

    @Suppress("DEPRECATION")
    internal fun installStatus(intent: Intent) {
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val prompt = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: return
                if (activity?.visible == true) activity?.startActivity(prompt) else {
                    val open = PendingIntent.getActivity(this, 3, prompt, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
                    manager.notify(3, Notification.Builder(this, ALERTS).setSmallIcon(R.drawable.ic_status)
                        .setContentTitle(text("Confirm PitoCORE installation")).setContentIntent(open).setAutoCancel(true).build())
                }
            }
            PackageInstaller.STATUS_SUCCESS, PackageInstaller.STATUS_FAILURE_ABORTED -> {
                manager.cancel(3)
                // Android reports a refusal by Play Protect the same way as a press on Cancel.
                if (intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)?.contains("VERIFICATION") == true) {
                    Toast.makeText(this, text("Play Protect blocked the installation. Try updating again and allow it when prompted."), Toast.LENGTH_LONG).show()
                }
            }
            else -> Toast.makeText(this, text("Android couldn't install the PitoCORE update."), Toast.LENGTH_LONG).show()
        }
    }
}

class ConnectionJob : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        (application as PitoApplication).reconnect()
        return false
    }

    override fun onStopJob(params: JobParameters) = false
}

class ConnectionService : Service() {
    private val widgets by lazy { ScreenReadings(application as PitoApplication) }

    override fun onDestroy() {
        widgets.stop()
        (application as PitoApplication).readings = null
        (application as PitoApplication).connected = false
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val app = application as PitoApplication
        if (!app.enabled() || !app.canNotify()) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForeground(CONNECTION_ID, app.connectionNotification())
        } catch (_: RuntimeException) {
            stopSelf()
            return START_NOT_STICKY
        }
        app.connected = true
        app.engine()
        app.event(mapOf("type" to "background", "on" to true))
        widgets.start()
        app.readings = widgets
        return START_STICKY
    }
}

class RuntimeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val app = context.applicationContext as PitoApplication
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
                MachineWidget.draw(app)
                if (app.enabled() && app.canNotify()) {
                    try {
                        app.enable()
                    } catch (_: IllegalStateException) {
                        // The OS can defer auto-start until the person next opens the app.
                    }
                }
            }
            STOP -> app.disable()
            DENY -> {
                val target = intent.data?.pathSegments ?: return
                if (target.size != 2) return
                val pending = goAsync()
                val main = Handler(Looper.getMainLooper())
                val finish = Runnable { pending.finish() }
                main.postDelayed(finish, 8000)
                app.event(mapOf("type" to "deny", "machine" to target[0], "request" to target[1]),
                    object : MethodChannel.Result {
                        var replied = false
                        override fun success(result: Any?) = done()
                        override fun error(code: String, message: String?, details: Any?) = done()
                        override fun notImplemented() = done()
                        private fun done() {
                            if (replied) return
                            replied = true
                            if (main.hasCallbacks(finish)) {
                                main.removeCallbacks(finish)
                                finish.run()
                            }
                        }
                    })
            }
            INSTALL -> app.installStatus(intent)
        }
    }
}
