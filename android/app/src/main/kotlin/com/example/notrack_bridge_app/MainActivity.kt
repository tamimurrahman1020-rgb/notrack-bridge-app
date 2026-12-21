package com.example.notrack_bridge_app

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val appChannel = "notrack_bridge/app"
    private val bridgeChannel = "notrack_bridge/native_bridge"

    override fun onCreate(savedInstanceState: Bundle?) {
        current = this
        super.onCreate(savedInstanceState)
    }

    override fun onResume() {
        super.onResume()
        current = this
        NativeBridge.attachIfPossible()
    }

    override fun onDestroy() {
        if (current === this) {
            current = null
            NativeBridge.stop()
        }
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, appChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startForegroundService" -> {
                        try {
                            BridgeForegroundService.start(this)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("START_FAILED", e.message, null)
                        }
                    }
                    "stopForegroundService" -> {
                        try {
                            BridgeForegroundService.stop(this)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("STOP_FAILED", e.message, null)
                        }
                    }
                    "isAndroid" -> result.success(true)
                    "requestNotificationPermission" -> {
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                            ) {
                                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 9001)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("NOTIF_PERM_FAILED", e.message, null)
                        }
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                val pm = getSystemService(POWER_SERVICE) as android.os.PowerManager
                                if (!pm.isIgnoringBatteryOptimizations(packageName)) {
                                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                                    intent.data = Uri.parse("package:$packageName")
                                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    startActivity(intent)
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

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, bridgeChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        val url = call.argument<String>("url") ?: "https://notrack.ai/chat"
                        val script = call.argument<String>("installScript") ?: ""
                        result.success(NativeBridge.start(this, url, script))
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

    companion object {
        @JvmStatic
        var current: MainActivity? = null
    }
}
