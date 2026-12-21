package com.example.notrack_bridge_app

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * Owns the single cached FlutterEngine used both by the foreground service
 * (headless: local API server + background WebView bridge) and by
 * MainActivity when the UI is opened.
 *
 * The engine lives in FlutterEngineCache and is never destroyed with the
 * activity, so the Dart runtime (API server on port 8787 and the native
 * background WebView) keeps running when the app UI is closed, backgrounded
 * or swiped away from recents.
 */
object BackgroundEngine {
    const val ENGINE_ID = "notrack_bridge_engine"
    private const val APP_CHANNEL = "notrack_bridge/app"
    private const val BRIDGE_CHANNEL = "notrack_bridge/native_bridge"

    fun ensureStarted(context: Context): FlutterEngine {
        val app = context.applicationContext
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE_ID)?.let { return it }
        synchronized(this) {
            cache.get(ENGINE_ID)?.let { return it }
            val engine = FlutterEngine(app)
            registerChannels(app, engine)
            cache.put(ENGINE_ID, engine)
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault()
            )
            return engine
        }
    }

    private fun registerChannels(app: Context, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, APP_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startForegroundService" -> {
                        try {
                            BridgeForegroundService.start(app)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("START_FAILED", e.message, null)
                        }
                    }
                    "stopForegroundService" -> {
                        try {
                            BridgeForegroundService.stop(app)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("STOP_FAILED", e.message, null)
                        }
                    }
                    "isAndroid" -> result.success(true)
                    "requestNotificationPermission" -> {
                        try {
                            val activity = MainActivity.current
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                                activity != null &&
                                activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                                PackageManager.PERMISSION_GRANTED
                            ) {
                                activity.requestPermissions(
                                    arrayOf(Manifest.permission.POST_NOTIFICATIONS), 9001
                                )
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("NOTIF_PERM_FAILED", e.message, null)
                        }
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                val pm = app.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
                                if (!pm.isIgnoringBatteryOptimizations(app.packageName)) {
                                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                                    intent.data = Uri.parse("package:${app.packageName}")
                                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    app.startActivity(intent)
                                }
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("BATTERY_FAILED", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(engine.dartExecutor.binaryMessenger, BRIDGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        val url = call.argument<String>("url") ?: "https://notrack.ai/chat"
                        val script = call.argument<String>("installScript") ?: ""
                        result.success(NativeBridge.start(app, url, script))
                    }
                    "reload" -> {
                        NativeBridge.reload()
                        result.success(true)
                    }
                    "stop" -> {
                        NativeBridge.stop()
                        result.success(true)
                    }
                    "eval" -> {
                        val script = call.argument<String>("script") ?: ""
                        NativeBridge.evaluate(script) { value -> result.success(value) }
                    }
                    "status" -> result.success(NativeBridge.status())
                    else -> result.notImplemented()
                }
            }
    }
}
