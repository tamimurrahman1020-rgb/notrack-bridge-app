package com.example.notrack_bridge_app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout

/**
 * WebView that never consumes touch events, so it can stay in the shown state
 * underneath the Flutter UI without stealing input.
 */
private class BackgroundWebView(context: Context) : WebView(context) {
    override fun dispatchTouchEvent(event: MotionEvent?): Boolean = false
    override fun dispatchGenericMotionEvent(event: MotionEvent?): Boolean = false
}

/**
 * A persistent, invisible WebView owned by the app (not tied to the Flutter
 * widget tree) that keeps the notrack.ai chat session alive while the app is
 * in the background. Flutter talks to it through a MethodChannel.
 */
object NativeBridge {
    private var webView: WebView? = null
    private var appContext: Context? = null
    private var installScript: String = ""
    private var loaded: Boolean = false
    private var lastUrl: String = ""
    private var lastError: String = ""
    private val mainHandler = Handler(Looper.getMainLooper())

    fun isRunning(): Boolean = webView != null

    @SuppressLint("SetJavaScriptEnabled")
    fun start(context: Context, url: String, script: String): Boolean {
        installScript = script
        appContext = context.applicationContext
        val existing = webView
        if (existing != null) {
            attachIfPossible()
            if (!loaded) {
                try {
                    existing.loadUrl(url)
                } catch (e: Exception) {
                    lastError = e.toString()
                }
            }
            return true
        }
        // Always use the application context: the WebView must outlive any
        // activity (the user may close the app UI while the bridge keeps
        // serving requests in the background).
        val ctx: Context = context.applicationContext
        return try {
            val wv = BackgroundWebView(ctx)
            wv.setBackgroundColor(Color.TRANSPARENT)
            wv.alpha = 0f
            wv.isFocusable = false
            wv.isFocusableInTouchMode = false
            wv.isClickable = false
            wv.isLongClickable = false
            wv.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                databaseEnabled = true
                mediaPlaybackRequiresUserGesture = false
                javaScriptCanOpenWindowsAutomatically = true
                cacheMode = android.webkit.WebSettings.LOAD_DEFAULT
                setSupportZoom(false)
                builtInZoomControls = false
                displayZoomControls = false
            }
            CookieManager.getInstance().apply {
                setAcceptCookie(true)
                setAcceptThirdPartyCookies(wv, true)
            }
            wv.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    super.onPageFinished(view, pageUrl)
                    loaded = true
                    lastUrl = pageUrl ?: ""
                    val w = view ?: webView
                    if (w != null && installScript.isNotEmpty()) {
                        try {
                            w.evaluateJavascript(installScript, null)
                        } catch (_: Exception) {
                        }
                    }
                }

                override fun onReceivedError(
                    view: WebView?,
                    request: WebResourceRequest?,
                    error: WebResourceError?
                ) {
                    super.onReceivedError(view, request, error)
                    if (request == null || request.isForMainFrame) {
                        lastError = error?.description?.toString() ?: "page load error"
                    }
                }

                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?
                ): Boolean = false

                override fun onRenderProcessGone(
                    view: WebView?,
                    detail: RenderProcessGoneDetail?
                ): Boolean {
                    // The WebView renderer was killed by the system (memory
                    // pressure). Recreate it instead of letting the system
                    // kill our whole process.
                    handleRendererGone(view, detail)
                    return true
                }
            }
            webView = wv
            loaded = false
            lastError = ""
            lastUrl = url
            attachToActivity(MainActivity.current, wv)
            wv.loadUrl(url)
            true
        } catch (e: Exception) {
            lastError = e.toString()
            webView = null
            false
        }
    }

    private fun handleRendererGone(view: WebView?, detail: RenderProcessGoneDetail?) {
        loaded = false
        lastError = "renderer process gone (crashed=${detail?.didCrash() == true})"
        try {
            (view?.parent as? ViewGroup)?.removeView(view)
        } catch (_: Exception) {
        }
        try {
            view?.destroy()
        } catch (_: Exception) {
        }
        if (webView === view) {
            webView = null
        }
        val ctx = appContext
        val url = lastUrl
        val script = installScript
        if (ctx != null && url.isNotEmpty()) {
            mainHandler.postDelayed({
                if (webView == null) {
                    start(ctx, url, script)
                }
            }, 1000)
        }
    }

    fun attachIfPossible() {
        val wv = webView ?: return
        attachToActivity(MainActivity.current, wv)
    }

    /// Detaches the WebView from a dying activity window without destroying
    /// it, so the page keeps running (and keeps its chat session/timers) in
    /// the background.
    fun detachFromActivity() {
        val wv = webView ?: return
        try {
            (wv.parent as? ViewGroup)?.removeView(wv)
        } catch (_: Exception) {
        }
    }

    private fun attachToActivity(activity: MainActivity?, wv: WebView) {
        if (activity == null) return
        try {
            val content = activity.findViewById<ViewGroup>(android.R.id.content) ?: return
            if (wv.parent === content) {
                // Keep it shown (alpha 0) so Chromium treats the page as visible
                // and keeps rAF/timers running while the app is in the foreground.
                wv.visibility = View.VISIBLE
                wv.alpha = 0f
                if (content.indexOfChild(wv) != 0) {
                    content.removeView(wv)
                    content.addView(wv, 0)
                }
                return
            }
            (wv.parent as? ViewGroup)?.removeView(wv)
            wv.layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
            wv.visibility = View.VISIBLE
            wv.alpha = 0f
            // Index 0: underneath the Flutter view, so it never blocks touches.
            content.addView(wv, 0)
        } catch (_: Exception) {
        }
    }

    fun reload() {
        val wv = webView ?: return
        loaded = false
        lastError = ""
        attachIfPossible()
        try {
            wv.reload()
        } catch (e: Exception) {
            lastError = e.toString()
        }
    }

    fun stop() {
        val wv = webView
        webView = null
        loaded = false
        lastUrl = ""
        if (wv != null) {
            try {
                (wv.parent as? ViewGroup)?.removeView(wv)
                wv.stopLoading()
                wv.loadUrl("about:blank")
                wv.destroy()
            } catch (_: Exception) {
            }
        }
    }

    fun evaluate(script: String, callback: (String?) -> Unit) {
        val wv = webView
        if (wv == null) {
            callback(null)
            return
        }
        val run = Runnable {
            try {
                wv.evaluateJavascript(script) { value -> callback(value) }
            } catch (e: Exception) {
                lastError = e.toString()
                callback(null)
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            run.run()
        } else {
            mainHandler.post(run)
        }
    }

    fun status(): Map<String, Any?> {
        return mapOf(
            "running" to (webView != null),
            "loaded" to loaded,
            "url" to lastUrl,
            "error" to lastError
        )
    }
}
