package ee.nekoko.nlpa2

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Storage for pending-eSIM-download notifications captured by
 * [EsimNotificationListener]. Raw title/text only; extraction of any
 * LPA code happens in Dart (EsimExportService) so it stays unit-tested.
 * Captures never leave the device except through the user's own share.
 */
object EsimCaptureStore {
    private const val PREFS = "esim_export_captures"
    private const val KEY = "captures_v1"
    private const val MAX_CAPTURES = 50

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    @Synchronized
    fun add(context: Context, pkg: String, title: String, text: String, time: Long) {
        val list = read(context)
        val entry = JSONObject()
            .put("package", pkg)
            .put("title", title)
            .put("text", text)
            .put("time", time)
        // Newest first, drop exact duplicates of the same notification.
        val out = JSONArray()
        out.put(entry)
        for (i in 0 until list.length()) {
            if (out.length() >= MAX_CAPTURES) break
            val old = list.getJSONObject(i)
            if (old.optString("package") == pkg &&
                old.optString("title") == title &&
                old.optString("text") == text
            ) {
                continue
            }
            out.put(old)
        }
        prefs(context).edit().putString(KEY, out.toString()).apply()
    }

    fun read(context: Context): JSONArray {
        val raw = prefs(context).getString(KEY, null) ?: return JSONArray()
        return try {
            JSONArray(raw)
        } catch (e: Exception) {
            JSONArray()
        }
    }

    fun clear(context: Context) {
        prefs(context).edit().remove(KEY).apply()
    }
}

/**
 * Watches for carrier/system "download / install eSIM" notifications so
 * the app can offer Create QR / Share for a pending download that cannot
 * install on this phone. Only eSIM-related notifications are stored.
 * Requires the user to grant notification access in Android settings.
 */
class EsimNotificationListener : NotificationListenerService() {
    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        val notification = sbn?.notification ?: return
        val pkg = sbn.packageName ?: return
        if (pkg == packageName) return

        val extras = notification.extras
        val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""
        val text = listOf(
            extras?.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString(),
            extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
            extras?.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString(),
        ).filterNotNull().distinct().joinToString("\n")

        if (!isEsimRelated(pkg, title, text)) return
        EsimCaptureStore.add(this, pkg, title, text, sbn.postTime)
    }

    private fun isEsimRelated(pkg: String, title: String, text: String): Boolean {
        val haystack = "$pkg\n$title\n$text".lowercase()
        if (haystack.contains("lpa:1\$")) return true
        val mentionsEsim = haystack.contains("esim") ||
            haystack.contains("e-sim") ||
            haystack.contains("embedded sim") ||
            pkg.lowercase().contains("euicc") ||
            pkg.lowercase().contains("esim")
        if (!mentionsEsim) return false
        // A pending download/install prompt, not just any eSIM mention.
        return haystack.contains("download") ||
            haystack.contains("install") ||
            haystack.contains("activate") ||
            haystack.contains("activation") ||
            haystack.contains("profile") ||
            haystack.contains("smdp") ||
            haystack.contains("sm-dp")
    }
}

/** Dart bridge: notification-access state, captures, Android share sheet. */
class EsimExportPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "ee.nekoko.esim_export")
        channel?.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.error("no_context", "Plugin not attached", null)
            return
        }
        when (call.method) {
            "isNotificationAccessGranted" -> {
                val enabled = NotificationManagerCompat.getEnabledListenerPackages(ctx)
                result.success(enabled.contains(ctx.packageName))
            }
            "openNotificationAccessSettings" -> {
                val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                // Deep-link to this app's toggle where supported (API 30+).
                if (android.os.Build.VERSION.SDK_INT >= 30) {
                    intent.putExtra(
                        Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME,
                        ComponentName(ctx, EsimNotificationListener::class.java)
                            .flattenToString(),
                    )
                }
                ctx.startActivity(intent)
                result.success(null)
            }
            "getCaptures" -> {
                val list = EsimCaptureStore.read(ctx)
                val out = ArrayList<Map<String, Any>>()
                for (i in 0 until list.length()) {
                    val o = list.getJSONObject(i)
                    out.add(
                        mapOf(
                            "package" to o.optString("package"),
                            "title" to o.optString("title"),
                            "text" to o.optString("text"),
                            "time" to o.optLong("time"),
                        ),
                    )
                }
                result.success(out)
            }
            "clearCaptures" -> {
                EsimCaptureStore.clear(ctx)
                result.success(null)
            }
            "shareText" -> {
                val text = call.argument<String>("text") ?: ""
                val subject = call.argument<String>("subject")
                val intent = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, text)
                    if (subject != null) putExtra(Intent.EXTRA_SUBJECT, subject)
                }
                ctx.startActivity(
                    Intent.createChooser(intent, subject ?: "Share eSIM")
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                result.success(true)
            }
            "sharePng" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val fileName = call.argument<String>("fileName") ?: "esim-qr.png"
                if (bytes == null) {
                    result.success(false)
                    return
                }
                try {
                    val dir = File(ctx.cacheDir, "esim_export").apply { mkdirs() }
                    val file = File(dir, fileName)
                    file.writeBytes(bytes)
                    val uri = FileProvider.getUriForFile(
                        ctx,
                        "${ctx.packageName}.esim_export.fileprovider",
                        file,
                    )
                    val intent = Intent(Intent.ACTION_SEND).apply {
                        type = "image/png"
                        putExtra(Intent.EXTRA_STREAM, uri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    ctx.startActivity(
                        Intent.createChooser(intent, "Share eSIM QR")
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                    result.success(true)
                } catch (e: Exception) {
                    result.error("share_failed", e.message, null)
                }
            }
            "shareToWhatsApp" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val fileName = call.argument<String>("fileName") ?: "esim-qr.png"
                val text = call.argument<String>("text") ?: ""
                if (bytes == null) {
                    result.success(false)
                    return
                }
                try {
                    val dir = File(ctx.cacheDir, "esim_export").apply { mkdirs() }
                    val file = File(dir, fileName)
                    file.writeBytes(bytes)
                    val uri = FileProvider.getUriForFile(
                        ctx,
                        "${ctx.packageName}.esim_export.fileprovider",
                        file,
                    )
                    var sent = false
                    for (pkg in listOf("com.whatsapp", "com.whatsapp.w4b")) {
                        val intent = Intent(Intent.ACTION_SEND).apply {
                            type = "image/png"
                            setPackage(pkg)
                            putExtra(Intent.EXTRA_STREAM, uri)
                            putExtra(Intent.EXTRA_TEXT, text)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        if (intent.resolveActivity(ctx.packageManager) != null) {
                            ctx.startActivity(intent)
                            sent = true
                            break
                        }
                    }
                    result.success(sent)
                } catch (e: Exception) {
                    result.error("share_failed", e.message, null)
                }
            }
            else -> result.notImplemented()
        }
    }
}
