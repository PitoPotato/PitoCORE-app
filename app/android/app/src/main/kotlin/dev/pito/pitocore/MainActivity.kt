package dev.pito.pitocore

import android.Manifest
import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.appwidget.AppWidgetManager
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.os.Handler
import android.os.Looper
import com.google.android.gms.common.moduleinstall.InstallStatusListener
import com.google.android.gms.common.moduleinstall.ModuleInstall
import com.google.android.gms.common.moduleinstall.ModuleInstallRequest
import com.google.android.gms.common.moduleinstall.ModuleInstallStatusUpdate
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlin.concurrent.thread

private const val PICK = 41
private const val NOTIFICATIONS = 42
private const val STORE = "AndroidKeyStore"

/** Serves the "pitocore/device" channel: keys in the Android Keystore, fingerprint, files and links. */
class MainActivity : FlutterActivity() {
    private val app get() = application as PitoApplication
    private var picking: MethodChannel.Result? = null
    private val report by lazy { SaveReport(this) }
    private var permission: MethodChannel.Result? = null
    private var notice: Intent? = null
    internal var visible = false
        private set

    override fun provideFlutterEngine(context: Context): FlutterEngine = app.engine()
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        app.activity = this
        accept(intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        if (app.activity == this) app.activity = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        accept(intent)
        if (visible) showNotice()
    }

    private fun accept(intent: Intent?) {
        when {
            intent?.action == REVIEW || intent?.action == OPEN_ALERTS || intent?.action == EDIT_WIDGET -> notice = intent
            intent?.data?.scheme == "pitocore" -> intent.dataString?.let(app::link)
        }
    }

    override fun onPostResume() {
        super.onPostResume()
        visible = true
        showNotice()
        if (app.enabled() && app.canNotify()) app.enable()
    }

    override fun onPause() {
        visible = false
        super.onPause()
    }

    private fun showNotice() {
        val intent = notice ?: return
        notice = null
        when (intent.action) {
            EDIT_WIDGET -> {
                val id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID)
                MachineWidget.configure(this, id)?.let { app.event(it) }
            }
            REVIEW -> {
                val target = intent.data?.pathSegments ?: return
                if (target.size == 2) app.event(mapOf("type" to "review", "machine" to target[0], "request" to target[1]))
            }
            OPEN_ALERTS -> {
                val target = intent.data?.pathSegments
                app.event(mapOf("type" to "alerts", "machine" to target?.getOrNull(0), "place" to target?.getOrNull(1)))
            }
        }
    }

    internal fun askNotifications(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            startActivity(Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, packageName))
            result.error("notification_permission", null, null)
            return
        }
        if (permission != null) return result.error("busy", null, null)
        permission = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATIONS)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != NOTIFICATIONS) return
        val result = permission ?: return
        permission = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            try {
                app.enable()
                result.success(null)
            } catch (error: Exception) {
                result.error("failed", error.javaClass.simpleName, null)
            }
        } else {
            result.error("notification_permission", null, null)
        }
    }

    internal fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createKey" -> background(result, "no_lock") {
                createKey(call.argument("name")!!, call.argument("guarded")!!)
            }
            "deleteKey" -> {
                KeyStore.getInstance(STORE).apply { load(null) }.deleteEntry(call.argument("name"))
                result.success(null)
            }
            "sign" -> sign(call.argument("name")!!, call.argument("data")!!, call.argument("reason")!!, result)
            "pick" -> {
                picking?.success(emptyList<String>())
                picking = result
                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), PICK)
            }
            "saveReport" -> report.show(result, call.argument<String>("text")!!)
            "publish" -> background(result, "failed") {
                publish(File(call.argument<String>("path")!!), call.argument("name")!!)
            }
            "copyExcerpt" -> {
                val uri = LogExcerpt.offer(this, call.argument<String>("text")!!)
                val clipboard = getSystemService(android.content.ClipboardManager::class.java)
                clipboard.setPrimaryClip(android.content.ClipData.newUri(contentResolver, "PitoCORE", uri))
                result.success(null)
            }
            "shareText" -> {
                val text = call.argument<String>("text")!!
                val send = Intent(Intent.ACTION_SEND).setType("text/plain")
                if (text.length <= 100000) {
                    send.putExtra(Intent.EXTRA_TEXT, text)
                } else {
                    // Large extras can exceed the Binder transaction limit.
                    send.putExtra(Intent.EXTRA_STREAM, LogExcerpt.offer(this, text))
                    send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                startActivity(Intent.createChooser(send, call.argument<String>("title")))
                result.success(null)
            }
            "open" -> {
                val uri = Uri.parse(call.argument("url"))
                val target = Intent(Intent.ACTION_VIEW, uri)
                if (uri.scheme == "rustdesk") target.setPackage("com.carriez.flutter_hbb")
                if (uri.scheme == "rustdesk" && target.resolveActivity(packageManager) == null) {
                    result.error("rustdesk_missing", null, null)
                } else {
                    startActivity(target)
                    result.success(null)
                }
            }
            "scan" -> scan(result)
            else -> result.notImplemented()
        }
    }

    /** Google's scanner holds the camera permission itself. A phone without it downloads it once, before the first scan. */
    private fun scan(result: MethodChannel.Result) {
        val scanner = GmsBarcodeScanning.getClient(this, GmsBarcodeScannerOptions.Builder()
            .setBarcodeFormats(Barcode.FORMAT_QR_CODE).enableAutoZoom().build())
        val modules = ModuleInstall.getClient(this)
        val main = Handler(Looper.getMainLooper())
        var waiting = true
        fun fail(code: String, error: Exception?) {
            if (waiting) result.error(code, error?.javaClass?.simpleName, null)
            waiting = false
        }
        fun start() {
            if (!waiting) return
            waiting = false
            scanner.startScan()
                .addOnSuccessListener { result.success(it.rawValue) }
                .addOnCanceledListener { result.success(null) }
                .addOnFailureListener { result.error("scan_failed", it.javaClass.simpleName, null) }
        }
        val listener = object : InstallStatusListener {
            override fun onInstallStatusUpdated(update: ModuleInstallStatusUpdate) {
                when (update.installState) {
                    ModuleInstallStatusUpdate.InstallState.STATE_COMPLETED -> start()
                    ModuleInstallStatusUpdate.InstallState.STATE_FAILED,
                    ModuleInstallStatusUpdate.InstallState.STATE_CANCELED -> fail("scan_download", null)
                    else -> return
                }
                modules.unregisterListener(this)
            }
        }
        modules.installModules(ModuleInstallRequest.newBuilder().addApi(scanner).setListener(listener).build())
            .addOnSuccessListener { if (it.areModulesAlreadyInstalled()) start() }
            .addOnFailureListener { fail("scan_download", it) }
        main.postDelayed({
            if (waiting) modules.unregisterListener(listener)
            fail("scan_download", null)
        }, 60_000)
    }

    private fun background(result: MethodChannel.Result, code: String, work: () -> Any?) {
        thread {
            try {
                val value = work()
                runOnUiThread { result.success(value) }
            } catch (error: Exception) {
                runOnUiThread { result.error(code, error.javaClass.simpleName, null) }
            }
        }
    }

    private fun createKey(name: String, guarded: Boolean): ByteArray {
        fun generate(strong: Boolean): ByteArray {
            val spec = KeyGenParameterSpec.Builder(name, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setIsStrongBoxBacked(strong)
            if (guarded) {
                // One verification covers the identity proofs for several cores in the same approval.
                spec.setUserAuthenticationRequired(true).setUserAuthenticationParameters(
                    if (name.startsWith("identity-")) SHARED_KEY_SECONDS else 0,
                    KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL)
            }
            val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, STORE)
            generator.initialize(spec.build())
            return generator.generateKeyPair().public.encoded
        }
        return try {
            generate(true)
        } catch (_: StrongBoxUnavailableException) {
            generate(false)
        }
    }

    /** With a reason, the key asks for the fingerprint or screen lock; the Keystore itself enforces it. */
    private fun sign(name: String, data: ByteArray, reason: String, result: MethodChannel.Result) {
        val shared = name.startsWith("identity-")
        val signature = if (shared) null else signer(name)
        val prompt = BiometricPrompt.Builder(this).setTitle("PitoCORE").setSubtitle(reason)
            .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
            .build()
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(auth: BiometricPrompt.AuthenticationResult) {
                try {
                    val proof = if (shared) signer(name) else auth.cryptoObject!!.signature!!
                    proof.update(data)
                    val signed = proof.sign()
                    if (shared) app.authorizeSharedKey()
                    result.success(signed)
                } catch (error: Exception) {
                    result.error("key_failed", error.javaClass.simpleName, null)
                }
            }

            override fun onAuthenticationError(code: Int, message: CharSequence) {
                val missing = code == BiometricPrompt.BIOMETRIC_ERROR_NO_DEVICE_CREDENTIAL
                result.error(if (missing) "no_lock" else "cancelled", message.toString(), null)
            }
        }
        if (signature == null) {
            prompt.authenticate(CancellationSignal(), mainExecutor, callback)
        } else {
            prompt.authenticate(BiometricPrompt.CryptoObject(signature), CancellationSignal(), mainExecutor, callback)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 43) return report.complete(resultCode, data)
        if (requestCode != PICK) return
        val result = picking ?: return
        picking = null
        val clip = data?.clipData
        val uris = when {
            resultCode != Activity.RESULT_OK || data == null -> emptyList()
            clip != null -> (0 until clip.itemCount).map { clip.getItemAt(it).uri }
            else -> listOfNotNull(data.data)
        }
        background(result, "failed") { uris.map(::copy) }
    }

    /** The app uploads from a copy, because a document has no path. The app deletes it afterwards. */
    private fun copy(uri: Uri): String {
        val shown = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
        val folder = File(cacheDir, "upload/${UUID.randomUUID()}").apply { mkdirs() }
        val file = File(folder, File(shown ?: "file").name.ifEmpty { "file" })
        contentResolver.openInputStream(uri)!!.use { input -> file.outputStream().use { input.copyTo(it) } }
        return file.path
    }

    private fun publish(file: File, name: String): String {
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)!!
        try {
            contentResolver.openOutputStream(uri)!!.use { output -> file.inputStream().use { it.copyTo(output) } }
        } catch (error: Exception) {
            contentResolver.delete(uri, null, null)
            throw error
        }
        contentResolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        file.delete()
        return name
    }
}
