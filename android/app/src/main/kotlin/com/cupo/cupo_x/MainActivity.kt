package com.cupo.cupo_x

import android.annotation.SuppressLint
import android.annotation.TargetApi
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.webkit.RenderProcessGoneDetail
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.LinkedHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.roundToInt

private const val TAG = "CupoX"

private val privateData = Regex(
    """(?i)(?:[a-z][a-z0-9+.-]{0,20}://\S+|(?:cookie|authorization|bearer|token|secret|password|passwd|pwd|key|signature|sign|sig)["']?\s*[:=].*|(?:bearer|token)\s+\S+|\b(?:\d{1,3}\.){3}\d{1,3}\b|(?<![\w:])(?=[\da-f:]*::|(?:[\da-f]{1,4}:){7})(?:[\da-f]{0,4}:){2,7}[\da-f]{0,4}(?![\w:]))"""
)
private fun redact(text: String) = privateData.replace(text, "<redacted>")
private fun ActivityManager.memory() = ActivityManager.MemoryInfo().also { getMemoryInfo(it) }
private fun javaCrashFile(context: Context) = File(context.filesDir, "cupox_native_crash.log")

private fun installCrashHandler(app: Context) {
    val prevHandler = Thread.getDefaultUncaughtExceptionHandler()
    Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
        try {
            val mem = (app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).memory()
            val header = "${System.currentTimeMillis()} thread=${thread.name}\n" +
                "availRamMb=${mem.availMem shr 20} totalRamMb=${mem.totalMem shr 20}\n"
            // Keep exception types and frames, never arbitrary media/error messages.
            val stack = Log.getStackTraceString(throwable).take(8192).lineSequence()
                .filter { it.startsWith("\tat ") || it.startsWith("Caused by: ") }
                .joinToString("\n") { it.removePrefix("Caused by: ").substringBefore(": ") }
            val bytes = redact(header + throwable.javaClass.name + "\n" + stack).toByteArray()
            javaCrashFile(app).outputStream().use { it.write(bytes, 0, minOf(bytes.size, 8192)) }
        } catch (e: Throwable) {
            Log.w(TAG, "Crash write failed: ${e.javaClass.simpleName}")
        } finally {
            prevHandler?.uncaughtException(thread, throwable)
        }
    }
}

private fun java.io.InputStream.snippet(size: Int) = use {
    val bytes = ByteArray(size)
    var offset = 0
    while (offset < size) {
        val count = it.read(bytes, offset, size - offset)
        if (count <= 0) break
        offset += count
    }
    String(bytes, 0, offset, Charsets.UTF_8)
}

private fun exitReasons(manager: ActivityManager, pkg: String): List<Map<String, Any>> {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
    return try {
        manager.getHistoricalProcessExitReasons(pkg, 0, 5).map { exit ->
            val reason = when (exit.reason) {
                ApplicationExitInfo.REASON_LOW_MEMORY -> "LOW_MEMORY"
                ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH_NATIVE"
                ApplicationExitInfo.REASON_ANR -> "ANR"
                ApplicationExitInfo.REASON_CRASH -> "CRASH"
                ApplicationExitInfo.REASON_USER_REQUESTED -> "USER_REQUESTED"
                ApplicationExitInfo.REASON_EXIT_SELF -> "EXIT_SELF"
                else -> "OTHER(${exit.reason})"
            }
            val trace = try {
                redact(exit.traceInputStream?.snippet(3072).orEmpty()).lineSequence()
                    .filter { it.trimStart().startsWith("at ") || it.trimStart().startsWith("#") }
                    .joinToString("\n")
            } catch (e: Exception) {
                Log.w(TAG, "Trace unavailable: ${e.javaClass.simpleName}")
                ""
            }
            mapOf("reason" to reason, "status" to exit.status, "timestamp" to exit.timestamp,
                "pssMb" to exit.pss / 1024, "rssMb" to exit.rss / 1024,
                "description" to redact(exit.description.orEmpty()).take(200), "traceSnippet" to trace)
        }
    } catch (e: RuntimeException) {
        Log.w(TAG, "Exit history unavailable: ${e.javaClass.simpleName}")
        emptyList()
    }
}

class MainActivity : FlutterActivity() {
    companion object {
        private val crashInstalled = AtomicBoolean(false)
        private const val DEVICE_CHANNEL = "com.cupo.x/device"
        private const val PLAYER_CONTROLS_CHANNEL = "com.cupo.x/player_controls"
        private const val UPDATER_CHANNEL = "com.cupo.x/updater"
        private const val JS_RUNTIME_CHANNEL = "com.cupo.x/js_runtime"
    }

    private var jsRuntime: CupoWebViewJsRuntime? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        if (crashInstalled.compareAndSet(false, true)) installCrashHandler(applicationContext)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val profile = getDeviceProfile()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAndroidTv" -> result.success(profile["isTv"])
                    "getDeviceProfile" -> result.success(profile)
                    "getCrashDiagnostics" -> {
                        val app = applicationContext
                        val pkg = packageName
                        val main = Handler(Looper.getMainLooper())
                        Thread {
                            val diagnostics = try {
                                val manager = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                                val mem = manager.memory()
                                val file = javaCrashFile(app)
                                mapOf(
                                    "device" to profile + mapOf("availRamMb" to (mem.availMem shr 20),
                                        "lowMemory" to mem.lowMemory),
                                    "nativeCrashLog" to if (file.exists()) file.inputStream().snippet(8192) else "",
                                    "exitReasons" to exitReasons(manager, pkg)
                                )
                            } catch (e: Exception) {
                                Log.w(TAG, "Diagnostics failed: ${e.javaClass.simpleName}")
                                main.post { result.error("diagnostics", "Diagnostics unavailable", null) }
                                return@Thread
                            }
                            main.post { result.success(diagnostics) }
                        }.start()
                    }
                    "clearNativeCrashLog" -> result.success(try {
                        val file = javaCrashFile(applicationContext)
                        if (file.exists() && !file.delete()) throw java.io.IOException()
                        true
                    } catch (e: Exception) {
                        Log.w(TAG, "Crash clear failed: ${e.javaClass.simpleName}")
                        false
                    })
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAYER_CONTROLS_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "beginSession", "endSession" -> result.success(null)
                    "getBrightness" -> result.success(readScreenBrightness())
                    "setBrightness" -> {
                        val raw = (call.argument<Number>("brightness"))?.toDouble() ?: 0.5
                        val clamped = raw.coerceIn(0.0, 1.0).toFloat()
                        applyScreenBrightness(clamped)
                        result.success(null)
                    }
                    "resetBrightness" -> {
                        applyScreenBrightness(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE)
                        result.success(null)
                    }
                    "getVolume" -> result.success(readMusicVolume())
                    "setVolume" -> {
                        val raw = (call.argument<Number>("volume"))?.toDouble() ?: 0.5
                        applyMusicVolume(raw.coerceIn(0.0, 1.0))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPrimaryAbi" -> {
                        val abi = Build.SUPPORTED_ABIS.firstOrNull() ?: ""
                        result.success(abi)
                    }
                    "canRequestPackageInstalls" -> {
                        val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            packageManager.canRequestPackageInstalls()
                        } else {
                            true
                        }
                        result.success(allowed)
                    }
                    "openUnknownSourcesSettings" -> {
                        openUnknownSourcesSettings()
                        result.success(true)
                    }
                    "installApk" -> {
                        val path = (call.argument<String>("path") ?: "").trim()
                        result.success(installApkFile(path))
                    }
                    "openUrl" -> {
                        val url = (call.argument<String>("url") ?: "").trim()
                        result.success(openExternalUrl(url))
                    }
                    "setKeepScreenOn" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        applyKeepScreenOn(enabled)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        val jsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, JS_RUNTIME_CHANNEL)
        jsRuntime?.disposeAll()
        val constrained = profile["isTv"] == true || profile["isLowRamDevice"] == true ||
            (profile["totalRamMb"] as Int) in 1..2560
        jsRuntime = CupoWebViewJsRuntime(applicationContext, jsChannel, constrained).also { runtime ->
            jsChannel.setMethodCallHandler { call, result ->
                runtime.handleMethodCall(call.method, call.arguments, result)
            }
        }
    }

    override fun onDestroy() {
        jsRuntime?.disposeAll()
        jsRuntime = null
        super.onDestroy()
    }

    private fun applyKeepScreenOn(enabled: Boolean) {
        runOnUiThread {
            try {
                if (enabled) {
                    window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            } catch (_: Throwable) {
                // Ignore window flag restrictions on unsupported OEM ROMs.
            }
        }
    }

    private fun openUnknownSourcesSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
        } catch (_: Throwable) {
            // Fallback to general app details if OEM TV lacks unknown-sources intent.
            try {
                val fallback = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(fallback)
            } catch (_: Throwable) {
                // Ignore if device blocks settings intents.
            }
        }
    }

    private fun installApkFile(path: String): String {
        if (path.isEmpty()) return "invalid_path"
        val apkFile = File(path)
        if (!apkFile.isFile) return "file_not_found"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            openUnknownSourcesSettings()
            return "permission_required"
        }

        return try {
            val uri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                apkFile
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            "launched"
        } catch (e: Throwable) {
            "error:${e.message ?: "unknown"}"
        }
    }

    private fun openExternalUrl(url: String): Boolean {
        if (url.isEmpty()) return false
        return try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun readScreenBrightness(): Double {
        try {
            val current = window?.attributes?.screenBrightness ?: -1f
            if (current >= 0f) {
                return current.coerceIn(0f, 1f).toDouble()
            }
            val sysRaw = Settings.System.getInt(
                contentResolver,
                Settings.System.SCREEN_BRIGHTNESS,
                128
            )
            val maxResId = resources.getIdentifier(
                "config_screenBrightnessSettingMaximum",
                "integer",
                "android"
            )
            var maxVal = if (maxResId != 0) {
                try {
                    resources.getInteger(maxResId)
                } catch (_: Throwable) {
                    255
                }
            } else {
                255
            }
            if (maxVal <= 0) maxVal = 255
            if (sysRaw > maxVal) {
                maxVal = if (sysRaw <= 2047) 2047 else 4095
            }
            return (sysRaw.toDouble() / maxVal.toDouble()).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            return 0.5
        }
    }

    private fun applyScreenBrightness(value: Float) {
        runOnUiThread {
            try {
                val win = window ?: return@runOnUiThread
                val attrs = win.attributes
                attrs.screenBrightness = value
                win.attributes = attrs
            } catch (_: Throwable) {
                // Ignore window attribute errors on unsupported ROMs.
            }
        }
    }

    private fun readMusicVolume(): Double {
        return try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                ?: return 0.5
            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            if (maxVol <= 0) return 0.5
            val curVol = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
            (curVol.toDouble() / maxVol.toDouble()).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            0.5
        }
    }

    private fun applyMusicVolume(normalized: Double) {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                ?: return
            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            if (maxVol <= 0) return
            val target = (normalized * maxVol).roundToInt().coerceIn(0, maxVol)
            audioManager.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
        } catch (_: Throwable) {
            // Ignore audio manager restrictions.
        }
    }

    private fun detectAndroidTv(): Boolean = try {
        val uiMode = getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
        uiMode?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION ||
            packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            !packageManager.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN)
    } catch (e: RuntimeException) {
        Log.w(TAG, "TV detection failed: ${e.javaClass.simpleName}")
        resources.configuration.uiMode and Configuration.UI_MODE_TYPE_MASK ==
            Configuration.UI_MODE_TYPE_TELEVISION
    }

    private fun getDeviceProfile(): Map<String, Any> {
        var totalRamMb = 0
        var isLowRamDevice = false
        try {
            val manager = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            isLowRamDevice = manager.isLowRamDevice
            totalRamMb = (manager.memory().totalMem shr 20).toInt()
        } catch (e: RuntimeException) {
            Log.w(TAG, "Memory probe failed: ${e.javaClass.simpleName}")
        }
        return mapOf(
            "isTv" to detectAndroidTv(),
            "totalRamMb" to totalRamMb,
            "isLowRamDevice" to isLowRamDevice,
            "abi" to (Build.SUPPORTED_ABIS.firstOrNull() ?: ""),
            "sdkInt" to Build.VERSION.SDK_INT,
            "model" to "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
        )
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        disableDefaultFocusHighlights(window?.decorView)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            disableDefaultFocusHighlights(window?.decorView)
        }
    }

    private fun disableDefaultFocusHighlights(view: View?) {
        if (view == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        view.defaultFocusHighlightEnabled = false
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                disableDefaultFocusHighlights(view.getChildAt(i))
            }
        }
    }
}

/**
 * Offscreen Android WebView JS runtime for CatVodOpen / TVBox `.js` spiders.
 * Zero `.so` footprint and 100% compatible with 32-bit `armeabi-v7a` Android TVs.
 */
private class CupoWebViewJsRuntime(
    private val appContext: Context,
    private val channel: MethodChannel,
    isTvOrLowRam: Boolean,
) {
    private data class PendingEval(
        val contextId: String,
        val result: MethodChannel.Result,
        val timeoutRunnable: Runnable,
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val webViews = LinkedHashMap<String, WebView>(4, 0.75f, true)
    private val pendingInits = HashMap<String, MethodChannel.Result>()
    private val pendingInitTimeouts = HashMap<String, Runnable>()
    private val pendingCalls = HashMap<String, PendingEval>()
    private val callSeq = AtomicLong(1L)
    private val maxContexts = if (isTvOrLowRam) 2 else 4
    private val idleTtlMs = 45_000L
    private val idleTimeouts = HashMap<String, Runnable>()
    private val createTimeoutMs = 8000L

    private inner class JsBridge(private val contextId: String) {
        @JavascriptInterface
        fun onHostReq(reqId: String, url: String, optionsJson: String) {
            mainHandler.post {
                channel.invokeMethod(
                    "hostReq",
                    mapOf("url" to url, "optionsJson" to optionsJson),
                    object : MethodChannel.Result {
                        override fun success(res: Any?) {
                            val respStr = (res as? String)
                                ?: "{\"code\":0,\"content\":\"\",\"headers\":{}}"
                            val wv = webViews[contextId] ?: return
                            val js = "window.__cupoResolveReq(${JSONObject.quote(reqId)}, ${JSONObject.quote(respStr)});"
                            wv.evaluateJavascript(js, null)
                        }

                        override fun error(code: String, msg: String?, details: Any?) {
                            val wv = webViews[contextId] ?: return
                            val fallback = "{\"code\":0,\"content\":\"\",\"headers\":{}}"
                            val js = "window.__cupoResolveReq(${JSONObject.quote(reqId)}, ${JSONObject.quote(fallback)});"
                            wv.evaluateJavascript(js, null)
                        }

                        override fun notImplemented() {
                            error("NOT_IMPL", null, null)
                        }
                    },
                )
            }
        }

        @JavascriptInterface
        fun onFinish(callId: String, payloadJson: String) {
            mainHandler.post {
                val entry = pendingCalls.remove(callId) ?: return@post
                mainHandler.removeCallbacks(entry.timeoutRunnable)
                scheduleIdleExpiry(entry.contextId)
                entry.result.success(payloadJson)
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    fun handleMethodCall(method: String, rawArgs: Any?, result: MethodChannel.Result) {
        val args = rawArgs as? Map<*, *>
        when (method) {
            "isAvailable" -> result.success(true)

            "createContext" -> {
                val contextId = (args?.get("contextId") as? String).orEmpty()
                val prelude = (args?.get("prelude") as? String).orEmpty()
                val initialLocalJson = (args?.get("initialLocalJson") as? String) ?: "{}"
                if (contextId.isEmpty()) {
                    result.error("INVALID_ARGS", "contextId required", null)
                    return
                }
                mainHandler.post {
                    try {
                        if (!evictIfNeeded(contextId)) {
                            result.error("BUSY", "WebView pool full ($maxContexts)", null)
                            return@post
                        }
                        val wv = WebView(appContext)
                        webViews[contextId] = wv
                        wv.settings.javaScriptEnabled = true
                        wv.settings.domStorageEnabled = true
                        wv.settings.allowFileAccess = false
                        wv.settings.allowContentAccess = false
                        wv.settings.blockNetworkLoads = true
                        wv.addJavascriptInterface(JsBridge(contextId), "CupoBridge")

                        pendingInits[contextId] = result
                        val timeoutTask = Runnable {
                            destroyContext(contextId, "WebView createContext timed out: $contextId")
                        }
                        pendingInitTimeouts[contextId] = timeoutTask
                        mainHandler.postDelayed(timeoutTask, createTimeoutMs)

                        wv.webViewClient = object : WebViewClient() {
                            @TargetApi(26)
                            override fun onRenderProcessGone(view: WebView?, detail: RenderProcessGoneDetail?): Boolean {
                                Log.w(TAG, "WebView render process gone for $contextId, didCrash=${detail?.didCrash()}")
                                if (webViews[contextId] === wv) {
                                    destroyContext(contextId, "WebView renderer terminated")
                                }
                                return true
                            }

                            override fun onPageFinished(view: WebView?, url: String?) {
                                if (pendingInits[contextId] !== result) return
                                val bootstrap = """
                                    if (typeof globalThis === 'undefined') { window.globalThis = window; }
                                    window.__cupoNativeReq = function(reqId, url, optsJson) {
                                      CupoBridge.onHostReq(String(reqId), String(url), String(optsJson || '{}'));
                                    };
                                    window.__cupoFinish = function(callId, payload) {
                                      CupoBridge.onFinish(String(callId), String(payload));
                                    };
                                    try { window.__cupoLocal = JSON.parse(${JSONObject.quote(initialLocalJson)}); }
                                    catch (_) { window.__cupoLocal = {}; }
                                """.trimIndent() + "\n" + prelude
                                wv.evaluateJavascript(bootstrap) {
                                    // A timeout or renderer death may have already failed this init.
                                    if (pendingInits[contextId] !== result) return@evaluateJavascript
                                    val cb = pendingInits.remove(contextId) ?: return@evaluateJavascript
                                    pendingInitTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
                                    if (webViews[contextId] !== wv) {
                                        cb.error("NO_CONTEXT", "WebView replaced before ready", null)
                                        return@evaluateJavascript
                                    }
                                    scheduleIdleExpiry(contextId)
                                    cb.success(true)
                                }
                            }
                        }
                        wv.loadDataWithBaseURL(
                            "https://cupo.local/",
                            "<!DOCTYPE html><html><head><meta charset='utf-8'></head><body></body></html>",
                            "text/html",
                            "utf-8",
                            null,
                        )
                    } catch (e: Throwable) {
                        pendingInits.remove(contextId)
                        pendingInitTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
                        webViews.remove(contextId)?.let { destroyWebView(it) }
                        Log.w(TAG, "WebView init failed: ${e.javaClass.simpleName}")
                        result.error("WEBVIEW_INIT_FAILED", "WebView init failed", null)
                    }
                }
            }

            "evalAsync" -> {
                val contextId = (args?.get("contextId") as? String).orEmpty()
                val script = (args?.get("script") as? String).orEmpty()
                val timeoutMs = ((args?.get("timeoutMs") as? Number)?.toLong() ?: 25000L)
                    .coerceAtLeast(1000L)
                mainHandler.post {
                    val wv = webViews[contextId]
                    if (wv == null) {
                        result.error("NO_CONTEXT", "WebView context not found: $contextId", null)
                        return@post
                    }
                    idleTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
                    val callId = "c_${callSeq.getAndIncrement()}"
                    val timeoutTask = Runnable {
                        val entry = pendingCalls.remove(callId) ?: return@Runnable
                        scheduleIdleExpiry(contextId)
                        entry.result.success("{\"ok\":false,\"error\":\"JS execution timed out\"}")
                    }
                    pendingCalls[callId] = PendingEval(contextId, result, timeoutTask)
                    mainHandler.postDelayed(timeoutTask, timeoutMs)

                    val runner = """
                        (function() {
                          var __cid = ${JSONObject.quote(callId)};
                          var __src = ${JSONObject.quote(script)};
                          try {
                            var __fn = new Function(__src);
                            window.__cupoRunAsync(__cid, async function() {
                              return await __fn();
                            });
                          } catch (e) {
                            window.__cupoFinish(__cid, JSON.stringify({
                              ok: false,
                              error: e && e.stack ? String(e.stack) : String(e)
                            }));
                          }
                        })();
                    """.trimIndent()
                    wv.evaluateJavascript(runner, null)
                }
            }

            "trimIdleContexts" -> mainHandler.post {
                for (id in webViews.keys.filterNot(::isContextBusy)) {
                    destroyContext(id, "WebView idle trim")
                }
                result.success(null)
            }

            "disposeContext" -> {
                val contextId = (args?.get("contextId") as? String).orEmpty()
                mainHandler.post {
                    destroyContext(contextId, "WebView context disposed: $contextId")
                    result.success(null)
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun isContextBusy(contextId: String): Boolean {
        if (pendingInits.containsKey(contextId)) return true
        return pendingCalls.values.any { it.contextId == contextId }
    }

    // Handler measures the TTL from the last completed init/eval using uptime.
    private fun scheduleIdleExpiry(contextId: String) {
        if (isContextBusy(contextId)) return
        val expiry = Runnable {
            if (!isContextBusy(contextId)) destroyContext(contextId, "WebView idle timeout")
        }
        idleTimeouts[contextId] = expiry
        mainHandler.postDelayed(expiry, idleTtlMs)
    }

    private fun evictIfNeeded(incomingId: String): Boolean {
        if (webViews.containsKey(incomingId) || pendingInits.containsKey(incomingId)) {
            destroyContext(incomingId, "WebView context replaced: $incomingId")
        }
        while (webViews.size >= maxContexts) {
            val evictKey = webViews.keys.firstOrNull { !isContextBusy(it) } ?: return false
            destroyContext(evictKey, "WebView context evicted (LRU): $evictKey")
        }
        return true
    }

    private fun destroyContext(contextId: String, reason: String) {
        idleTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
        pendingInitTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
        pendingInits.remove(contextId)?.error("NO_CONTEXT", reason, null)

        val toFail = pendingCalls.entries.filter { it.value.contextId == contextId }.map { it.key }
        for (callId in toFail) {
            val entry = pendingCalls.remove(callId) ?: continue
            mainHandler.removeCallbacks(entry.timeoutRunnable)
            entry.result.error("NO_CONTEXT", reason, null)
        }

        webViews.remove(contextId)?.let { destroyWebView(it) }
    }

    private fun destroyWebView(wv: WebView) {
        try {
            // A dead renderer must not be used again, even for stopLoading().
            wv.destroy()
        } catch (e: RuntimeException) {
            Log.w(TAG, "WebView destroy failed: ${e.javaClass.simpleName}")
        }
    }

    fun disposeAll() {
        mainHandler.post {
            val allIds = (webViews.keys + pendingInits.keys + pendingCalls.values.map { it.contextId }).toSet()
            for (id in allIds) {
                destroyContext(id, "WebView runtime disposed")
            }
        }
    }
}
