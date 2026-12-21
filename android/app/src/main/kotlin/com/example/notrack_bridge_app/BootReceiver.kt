package com.example.notrack_bridge_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action == Intent.ACTION_BOOT_COMPLETED ||
            action == "android.intent.action.QUICKBOOT_POWERON" ||
            action == Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            // Start the foreground service; it hosts the cached FlutterEngine
            // so the API server and background bridge come up without opening
            // the app UI.
            try {
                BridgeForegroundService.start(context)
            } catch (_: Exception) {
            }
        }
    }
}
