import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/chat_message.dart';
import 'headless_bridge.dart';
import 'local_api_server.dart';
import 'settings_service.dart';

/// Single app-wide runtime that owns the local API server and the native
/// background WebView bridge.
///
/// It is bootstrapped from `main()` so it runs even when the Android
/// foreground service started the Flutter engine without any UI attached
/// (after boot, after the task is swiped away, or while the user is in
/// another app such as OpenCode). The visible UI only attaches observers and
/// optional "visible WebView" helpers.
class BridgeRuntime extends ChangeNotifier {
  static final BridgeRuntime instance = BridgeRuntime._();
  BridgeRuntime._();

  static const MethodChannel _appChannel = MethodChannel('notrack_bridge/app');

  final LocalApiServer _apiServer = LocalApiServer();
  final SettingsService _settings = SettingsService();
  final HeadlessBridge _headless = HeadlessBridge();

  final List<ChatMessage> messages = [];

  String apiKey = '';
  int apiPort = SettingsService.defaultPort;
  bool serverRunning = false;
  String serverStatus = 'Server stopped';
  bool bgReady = false;
  bool bgLoggedIn = false;
  String bgStatus = 'Background bridge not started';
  String status = 'Starting...';

  Future<void> _sendQueue = Future<void>.value();
  Timer? _keepAliveTimer;
  int inFlight = 0;
  Map<String, dynamic> lastRequest = {};

  bool _bootstrapped = false;

  // Hooks provided by the visible UI while an activity is attached.
  Future<Map<String, dynamic>> Function()? visibleDebugProvider;
  Future<void> Function()? visibleTick;
  Future<String> Function(String prompt, Duration timeout)? visibleSender;

  LocalApiServer get apiServer => _apiServer;
  HeadlessBridge get headless => _headless;
  SettingsService get settings => _settings;

  Future<void> bootstrap() async {
    if (_bootstrapped) return;
    _bootstrapped = true;
    _headless.onSnapshot = _onHeadlessSnapshot;
    _headless.onStatus = _onHeadlessStatus;
    apiKey = await _settings.getOrCreateApiKey();
    apiPort = await _settings.getPort();
    _apiServer.updateApiKey(apiKey);
    _apiServer.updateChatHandler(sendPromptAndWaitReply);
    _apiServer.debugProvider = buildDebugInfo;
    _apiServer.evalHandler = _headless.evalRaw;
    final enabled = await _settings.getEnabled();
    // Start the invisible background WebView early so the bridge is ready
    // even before the API server is toggled on.
    unawaited(_headless.start());
    if (enabled) {
      await startServer();
    } else {
      notifyListeners();
    }
  }

  void setStatus(String value) {
    if (status == value) return;
    status = value;
    notifyListeners();
  }

  void _onHeadlessStatus(String value) {
    if (bgStatus == value) return;
    bgStatus = value;
    notifyListeners();
  }

  void _onHeadlessSnapshot(BridgeSnapshot snap) {
    bgReady = _headless.isReady;
    bgLoggedIn = snap.loggedIn;
    mergeMessages(snap.messages);
    notifyListeners();
  }

  void mergeMessages(List<ChatMessage> incoming) {
    for (final m in incoming) {
      if (m.localOnly) continue;
      final exists = messages.any(
        (e) => e.role == m.role && e.text == m.text,
      );
      if (!exists) messages.add(m);
    }
  }

  /// Records a prompt sent through the chat handler (OpenCode → local API
  /// → app) in the message list, even if the site never echoed the rows back.
  void recordPromptAndReply(String prompt, String? reply) {
    var changed = false;
    if (!messages.any((m) => m.role == 'user' && m.text == prompt)) {
      messages.add(ChatMessage(role: 'user', text: prompt, localOnly: true));
      changed = true;
    }
    if (reply != null &&
        reply.trim().isNotEmpty &&
        !messages.any((m) => m.role == 'assistant' && m.text == reply)) {
      messages.add(ChatMessage(role: 'assistant', text: reply));
      changed = true;
    }
    if (changed) notifyListeners();
  }

  Future<Map<String, dynamic>> buildDebugInfo() async {
    Map<String, dynamic> headlessInfo;
    try {
      headlessInfo = await _headless.debugInfo();
    } catch (e) {
      headlessInfo = {'error': e.toString()};
    }
    Map<String, dynamic> visibleInfo;
    final provider = visibleDebugProvider;
    if (provider == null) {
      visibleInfo = {'error': 'UI not attached'};
    } else {
      try {
        visibleInfo = await provider();
      } catch (e) {
        visibleInfo = {'error': e.toString()};
      }
    }
    return {
      'headless': headlessInfo,
      'visible': visibleInfo,
      'bgReady': bgReady,
      'bgLoggedIn': bgLoggedIn,
      'bgStatus': bgStatus,
      'status': status,
      'serverRunning': serverRunning,
      'inFlight': inFlight,
      'lastRequest': lastRequest,
    };
  }

  void _ensureKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      try {
        await _headless.snapshot();
      } catch (_) {}
      try {
        await visibleTick?.call();
      } catch (_) {}
    });
  }

  Future<void> startServer({bool userInitiated = false}) async {
    try {
      await _apiServer.start(
        port: apiPort,
        apiKey: apiKey,
        chatHandler: sendPromptAndWaitReply,
      );
      await _settings.setEnabled(true);
      try {
        await WakelockPlus.enable();
      } catch (_) {}
      try {
        await _appChannel.invokeMethod('requestNotificationPermission');
      } catch (_) {}
      try {
        await _appChannel.invokeMethod('startForegroundService');
      } catch (_) {}
      if (userInitiated) {
        try {
          await _appChannel.invokeMethod('requestIgnoreBatteryOptimizations');
        } catch (_) {}
      }
      await _headless.start();
      _ensureKeepAlive();
      serverRunning = true;
      serverStatus = 'Server running on port ${_apiServer.port}';
      bgReady = _headless.isReady;
      bgLoggedIn = _headless.isLoggedIn;
      notifyListeners();
    } catch (e) {
      serverRunning = false;
      serverStatus = 'Server start failed: $e';
      notifyListeners();
    }
  }

  Future<void> stopServer() async {
    await _apiServer.stop();
    await _settings.setEnabled(false);
    try {
      await WakelockPlus.disable();
    } catch (_) {}
    try {
      await _appChannel.invokeMethod('stopForegroundService');
    } catch (_) {}
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    serverRunning = false;
    serverStatus = 'Server stopped';
    notifyListeners();
  }

  Future<void> toggleServer(bool value) async {
    if (value) {
      await startServer(userInitiated: true);
    } else {
      await stopServer();
    }
  }

  Future<String> regenerateApiKey() async {
    apiKey = await _settings.regenerateApiKey();
    _apiServer.updateApiKey(apiKey);
    notifyListeners();
    return apiKey;
  }

  Future<void> setApiKey(String key) async {
    apiKey = key;
    await _settings.setApiKeyValue(key);
    _apiServer.updateApiKey(apiKey);
    notifyListeners();
  }

  Future<void> updatePort(int port) async {
    apiPort = port;
    await _settings.setPort(port);
    if (serverRunning) {
      await startServer();
    } else {
      notifyListeners();
    }
  }

  /// Sends a prompt to the website chat and waits for the assistant reply.
  /// Serialized so concurrent API calls don't collide.
  Future<String> sendPromptAndWaitReply(String prompt,
      {Duration timeout = const Duration(seconds: 180)}) {
    final completer = Completer<String>();
    lastRequest = {
      'promptPreview':
          prompt.length > 120 ? '${prompt.substring(0, 120)}...' : prompt,
      'queuedAt': DateTime.now().toIso8601String(),
      'timeoutSeconds': timeout.inSeconds,
    };
    _sendQueue = _sendQueue.catchError((_) {}).then((_) async {
      inFlight++;
      lastRequest = {
        ...lastRequest,
        'startedAt': DateTime.now().toIso8601String(),
      };
      try {
        final result =
            await _sendPromptAndWaitReplyInternal(prompt, timeout: timeout);
        recordPromptAndReply(prompt, result);
        lastRequest = {
          ...lastRequest,
          'finishedAt': DateTime.now().toIso8601String(),
          'ok': true,
        };
        if (!completer.isCompleted) completer.complete(result);
      } catch (e, st) {
        // The prompt may already have been handed to the site (e.g. a reply
        // timeout) even though we got no reply back.
        recordPromptAndReply(prompt, null);
        lastRequest = {
          ...lastRequest,
          'finishedAt': DateTime.now().toIso8601String(),
          'ok': false,
          'error': e.toString(),
        };
        if (!completer.isCompleted) completer.completeError(e, st);
      } finally {
        inFlight--;
        notifyListeners();
      }
    });
    return completer.future;
  }

  Future<String> _sendPromptAndWaitReplyInternal(String prompt,
      {required Duration timeout}) async {
    try {
      await _headless.start();
      if (!_headless.isRunning) {
        throw StateError(_headless.lastError.isNotEmpty
            ? _headless.lastError
            : 'Background bridge not running');
      }
      final reply = await _headless.sendAndWait(prompt, timeout: timeout);
      bgReady = _headless.isReady;
      bgLoggedIn = _headless.isLoggedIn;
      bgStatus = 'Background bridge connected (ready for OpenCode)';
      status = 'AI replied via background bridge.';
      notifyListeners();
      return reply;
    } on TimeoutException {
      // The prompt may already have been sent to the website; do not resend.
      rethrow;
    } on BridgeRequestException {
      // The prompt was already handed to the site; resending through the
      // visible view would duplicate the user's message.
      rethrow;
    } catch (e) {
      bgReady = false;
      bgLoggedIn = false;
      bgStatus = 'Background bridge error: $e';
      notifyListeners();
      final visible = visibleSender;
      if (visible == null) {
        // Headless / UI closed: there is no visible WebView to fall back to.
        throw BridgeUnavailableException('Background bridge failed: $e');
      }
      debugPrint('Headless bridge failed: $e — falling back to visible WebView');
      return visible(prompt, timeout);
    }
  }
}
