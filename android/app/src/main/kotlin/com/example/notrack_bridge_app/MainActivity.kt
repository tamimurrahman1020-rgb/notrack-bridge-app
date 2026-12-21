package com.example.notrack_bridge_app

import android.content.Context
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        current = this
        super.onCreate(savedInstanceState)
        // Tell Dart that a UI view is available so it can (re)attach the
        // widget tree. The Flutter engine itself is owned by BackgroundEngine
        // and keeps running after this activity is destroyed.
        invokeDart("uiAttached")
    }

    override fun onResume() {
        super.onResume()
        current = this
        NativeBridge.attachIfPossible()
    }

    override fun onDestroy() {
        if (current === this) {
            current = null
            invokeDart("uiDetached")
            // Keep the background WebView alive: only detach it from this
            // activity's window. The foreground service + cached engine keep
            // the bridge and the local API server running after the UI closes
            // or the task is swiped away.
            NativeBridge.detachFromActivity()
        }
        super.onDestroy()
    }

    private fun invokeDart(method: String) {
        try {
            flutterEngine?.let {
                MethodChannel(it.dartExecutor.binaryMessenger, APP_CHANNEL)
                    .invokeMethod(method, null)
            }
        } catch (_: Exception) {
        }
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine {
        return BackgroundEngine.ensureStarted(context)
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    companion object {
        private const val APP_CHANNEL = "notrack_bridge/app"

        @JvmStatic
        var current: MainActivity? = null
    }
}
