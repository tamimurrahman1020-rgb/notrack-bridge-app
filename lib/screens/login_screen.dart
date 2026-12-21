import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/chat_message.dart';
import '../services/bridge_service.dart';
import '../services/headless_bridge.dart';
import '../services/local_api_server.dart';
import '../services/settings_service.dart';
import 'chat_screen.dart';
import 'server_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> with WidgetsBindingObserver {
  late final WebViewController _controller;
  bool _loading = true;
  bool _loggedInHint = false;
  bool _showWebView = true;
  String _status = 'Loading notrack.ai...';
  final List<ChatMessage> _messages = [];
  String _lastBridgeRaw = '';

  final LocalApiServer _apiServer = LocalApiServer();
  final SettingsService _settings = SettingsService();
  final HeadlessBridge _headless = HeadlessBridge();
  static const MethodChannel _appChannel = MethodChannel('notrack_bridge/app');
  String _apiKey = '';
  int _apiPort = SettingsService.defaultPort;
  bool _serverRunning = false;
  String _serverStatus = 'Server stopped';
  bool _bgReady = false;
  bool _bgLoggedIn = false;
  String _bgStatus = 'Background bridge not started';
  Future<void> _sendQueue = Future<void>.value();
  Timer? _keepAliveTimer;
  int _inFlight = 0;
  Map<String, dynamic> _lastRequest = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _headless.onSnapshot = _onHeadlessSnapshot;
    _headless.onStatus = _onHeadlessStatus;

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _status = 'Loading page...';
            });
          },
          onPageFinished: (_) async {
            if (!mounted) return;
            setState(() {
              _loading = false;
              _status = 'Page loaded. Login if needed, then open chat UI.';
            });
            await _controller.runJavaScript(BridgeScripts.installObserver());
            await _controller.runJavaScript(BridgeScripts.requestState());
          },
          onWebResourceError: (error) {
            if (!mounted) return;
            setState(() {
              _loading = false;
              _status = 'Load error: ${error.description}';
            });
          },
        ),
      )
      ..addJavaScriptChannel(
        'Bridge',
        onMessageReceived: _onBridgeMessage,
      )
      ..loadRequest(Uri.parse(BridgeConfig.chatUrl));
    _initApiServer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_serverRunning && !_headless.isRunning) {
        unawaited(_headless.start());
      }
    }
  }

  void _onHeadlessStatus(String status) {
    if (!mounted || _bgStatus == status) return;
    setState(() => _bgStatus = status);
  }

  void _onHeadlessSnapshot(BridgeSnapshot snap) {
    if (!mounted) return;
    final ready = _headless.isReady;
    final newStatus = snap.loggedIn
        ? 'Background bridge connected (ready for OpenCode)'
        : 'Background bridge loaded — login on website, then refresh';
    setState(() {
      _bgReady = ready;
      _bgLoggedIn = snap.loggedIn;
      _bgStatus = newStatus;
    });
    _mergeMessages(snap.messages);
  }

  void _onBridgeMessage(JavaScriptMessage message) {
    _lastBridgeRaw = message.message;
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      final type = data['type'];
      if (type == 'state') {
        final loggedIn = data['loggedIn'] == true;
        final wasLoggedIn = _loggedInHint;
        if (mounted) {
          setState(() {
            _loggedInHint = loggedIn;
            _status = loggedIn
                ? 'Website ready. You can open the app chat interface.'
                : 'Please login on the website, then continue.';
          });
        }
        if (loggedIn && !wasLoggedIn) {
          // Let the visible WebView finish storing cookies, then reload the
          // background WebView so it picks up the logged-in session.
          Future<void>.delayed(const Duration(milliseconds: 900), () {
            if (mounted && _headless.isRunning) {
              _headless.reload();
            }
          });
        }
      } else if (type == 'messages') {
        final list = (data['messages'] as List? ?? [])
            .whereType<Map>()
            .map((m) => ChatMessage(
                  role: (m['role'] ?? 'unknown').toString(),
                  text: (m['text'] ?? '').toString(),
                ))
            .where((m) => m.text.trim().isNotEmpty)
            .toList();
        _mergeMessages(list);
      } else if (type == 'ready') {
        _controller.runJavaScript(BridgeScripts.requestState());
      }
    } catch (_) {
      // ignore non-JSON messages
    }
  }

  void _mergeMessages(List<ChatMessage> incoming) {
    if (!mounted) return;
    // Merge the page's latest messages into our list. Messages we added
    // locally (sent from the app chat UI) are kept unless the page reports
    // the same message.
    setState(() {
      for (final m in incoming) {
        if (m.localOnly) continue;
        final exists = _messages.any(
          (e) => e.role == m.role && e.text == m.text,
        );
        if (!exists) {
          _messages.add(m);
        }
      }
    });
  }

  /// Records a prompt sent through the chat handler (OpenCode → local API
  /// → app) in the on-screen message list, even if the site never echoed
  /// the rows back.
  void _recordPromptAndReply(String prompt, String? reply) {
    if (!mounted) return;
    setState(() {
      if (!_messages.any((m) => m.role == 'user' && m.text == prompt)) {
        _messages.add(ChatMessage(role: 'user', text: prompt, localOnly: true));
      }
      if (reply != null &&
          reply.trim().isNotEmpty &&
          !_messages.any((m) => m.role == 'assistant' && m.text == reply)) {
        _messages.add(ChatMessage(role: 'assistant', text: reply));
      }
    });
  }

  /// Sends through the visible WebView. Only used as a foreground fallback
  /// when the native background bridge is unavailable.
  Future<void> _sendToWebsiteVisible(String text) async {
    final js = BridgeScripts.sendMessage(text);
    final result = await _controller
        .runJavaScriptReturningResult(js)
        .timeout(const Duration(seconds: 10));
    if (mounted) {
      setState(() {
        final exists = _messages.any((e) => e.role == 'user' && e.text == text);
        if (!exists) {
          _messages.add(ChatMessage(role: 'user', text: text, localOnly: true));
        }
        _status = 'Message sent (website view). Waiting for AI reply...';
      });
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    try {
      await _controller
          .runJavaScript(BridgeScripts.requestState())
          .timeout(const Duration(seconds: 8));
    } catch (_) {}
    debugPrint('visible send result: $result');
  }

  Future<void> _refreshBridge() async {
    await _controller.runJavaScript(BridgeScripts.installObserver());
    await _controller.runJavaScript(BridgeScripts.requestState());
    if (_headless.isRunning) {
      await _headless.reload();
    } else {
      await _headless.start();
    }
  }

  void _openChatUi() {
    setState(() {
      _showWebView = false;
    });
    if (!_headless.isRunning) {
      unawaited(_headless.start());
    } else if (!_headless.isLoggedIn) {
      unawaited(_headless.reload());
    }
  }

  void _openWebsite() {
    setState(() {
      _showWebView = true;
    });
  }

  Future<void> _initApiServer() async {
    _apiKey = await _settings.getOrCreateApiKey();
    _apiPort = await _settings.getPort();
    final enabled = await _settings.getEnabled();
    _apiServer.updateApiKey(_apiKey);
    _apiServer.updateChatHandler(sendPromptAndWaitReply);
    _apiServer.debugProvider = _buildDebugInfo;
    _apiServer.evalHandler = _headless.evalRaw;
    // Start the invisible background WebView early so the app chat UI works
    // even when the local API server is toggled off.
    unawaited(_headless.start());
    if (enabled) {
      await _startServer();
    } else {
      if (mounted) setState(() {});
    }
  }

  Future<Map<String, dynamic>> _buildDebugInfo() async {
    Map<String, dynamic> headlessInfo;
    try {
      headlessInfo = await _headless.debugInfo();
    } catch (e) {
      headlessInfo = {'error': e.toString()};
    }
    Map<String, dynamic> visibleInfo;
    try {
      final raw = await _controller
          .runJavaScriptReturningResult(BridgeScripts.debug())
          .timeout(const Duration(seconds: 8));
      visibleInfo = {'raw': _visibleRawToString(raw)};
    } catch (e) {
      visibleInfo = {'error': e.toString()};
    }
    return {
      'headless': headlessInfo,
      'visible': visibleInfo,
      'bgReady': _bgReady,
      'bgLoggedIn': _bgLoggedIn,
      'bgStatus': _bgStatus,
      'status': _status,
      'serverRunning': _serverRunning,
      'inFlight': _inFlight,
      'lastRequest': _lastRequest,
    };
  }

  String _visibleRawToString(dynamic raw) {
    if (raw == null) return '';
    var v = raw.toString();
    for (var i = 0; i < 2; i++) {
      try {
        final d = jsonDecode(v);
        if (d is String) {
          v = d;
          continue;
        }
        return jsonEncode(d);
      } catch (_) {
        break;
      }
    }
    return v;
  }

  Future<void> _startServer({bool userInitiated = false}) async {
    try {
      await _apiServer.start(
        port: _apiPort,
        apiKey: _apiKey,
        chatHandler: sendPromptAndWaitReply,
      );
      await _settings.setEnabled(true);
      await WakelockPlus.enable();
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
      _keepAliveTimer?.cancel();
      _keepAliveTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
        try {
          await _headless.snapshot();
        } catch (_) {}
        try {
          await _controller.runJavaScript(BridgeScripts.requestState());
        } catch (_) {}
      });
      if (!mounted) return;
      setState(() {
        _serverRunning = true;
        _serverStatus = 'Server running on port ${_apiServer.port}';
        _bgReady = _headless.isReady;
        _bgLoggedIn = _headless.isLoggedIn;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _serverRunning = false;
        _serverStatus = 'Server start failed: $e';
      });
    }
  }

  Future<void> _stopServer() async {
    await _apiServer.stop();
    await _settings.setEnabled(false);
    await WakelockPlus.disable();
    try {
      await _appChannel.invokeMethod('stopForegroundService');
    } catch (_) {}
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    if (!mounted) return;
    setState(() {
      _serverRunning = false;
      _serverStatus = 'Server stopped';
    });
  }

  Future<void> _toggleServer(bool value) async {
    if (value) {
      await _startServer(userInitiated: true);
    } else {
      await _stopServer();
    }
  }

  Future<String> _regenerateApiKey() async {
    _apiKey = await _settings.regenerateApiKey();
    _apiServer.updateApiKey(_apiKey);
    if (mounted) setState(() {});
    return _apiKey;
  }

  Future<void> _setApiKey(String key) async {
    _apiKey = key;
    await _settings.setApiKeyValue(key);
    _apiServer.updateApiKey(_apiKey);
    if (mounted) setState(() {});
  }

  Future<void> _updatePort(int port) async {
    _apiPort = port;
    await _settings.setPort(port);
    if (_serverRunning) {
      await _startServer();
    } else if (mounted) {
      setState(() {});
    }
  }

  Future<String> _localIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('10.') || ip.startsWith('192.168.') || ip.startsWith('172.')) {
            return ip;
          }
        }
      }
      for (final iface in interfaces) {
        if (iface.addresses.isNotEmpty) return iface.addresses.first.address;
      }
    } catch (_) {}
    return '127.0.0.1';
  }

  Future<void> _openServerScreen() async {
    final ip = await _localIp();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ServerScreen(
          serverRunning: _serverRunning,
          serverStatus: _serverStatus,
          apiKey: _apiKey,
          port: _apiPort,
          localIp: ip,
          logs: _apiServer.logs,
          backgroundStatus: _bgStatus,
          onToggleServer: _toggleServer,
          onRegenerateKey: _regenerateApiKey,
          onPortChanged: _updatePort,
          onRefresh: () async {
            await _refreshBridge();
            if (mounted) setState(() {});
          },
          onSetApiKey: _setApiKey,
          onReconnectBackground: () async {
            await _headless.reload();
            await Future<void>.delayed(const Duration(seconds: 5));
            return _bgStatus;
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  /// Sends a prompt to the website chat and waits for the assistant reply.
  /// Serialized so concurrent API calls don't collide.
  Future<String> sendPromptAndWaitReply(String prompt, {Duration timeout = const Duration(seconds: 180)}) {
    final completer = Completer<String>();
    _lastRequest = {
      'promptPreview': prompt.length > 120 ? '${prompt.substring(0, 120)}...' : prompt,
      'queuedAt': DateTime.now().toIso8601String(),
      'timeoutSeconds': timeout.inSeconds,
    };
    _sendQueue = _sendQueue.catchError((_) {}).then((_) async {
      _inFlight++;
      _lastRequest = {
        ..._lastRequest,
        'startedAt': DateTime.now().toIso8601String(),
      };
      try {
        final result = await _sendPromptAndWaitReplyInternal(prompt, timeout: timeout);
        _recordPromptAndReply(prompt, result);
        _lastRequest = {
          ..._lastRequest,
          'finishedAt': DateTime.now().toIso8601String(),
          'ok': true,
        };
        if (!completer.isCompleted) completer.complete(result);
      } catch (e, st) {
        // The prompt may already have been handed to the site (e.g. a reply
        // timeout) even though we got no reply back.
        _recordPromptAndReply(prompt, null);
        _lastRequest = {
          ..._lastRequest,
          'finishedAt': DateTime.now().toIso8601String(),
          'ok': false,
          'error': e.toString(),
        };
        if (!completer.isCompleted) completer.completeError(e, st);
      } finally {
        _inFlight--;
      }
    });
    return completer.future;
  }

  Future<String> _sendPromptAndWaitReplyInternal(String prompt, {required Duration timeout}) async {
    try {
      await _headless.start();
      if (!_headless.isRunning) {
        throw StateError(_headless.lastError.isNotEmpty
            ? _headless.lastError
            : 'Background bridge not running');
      }
      final reply = await _headless.sendAndWait(prompt, timeout: timeout);
      if (mounted) {
        setState(() {
          _bgReady = _headless.isReady;
          _bgLoggedIn = _headless.isLoggedIn;
          _bgStatus = 'Background bridge connected (ready for OpenCode)';
          _status = 'AI replied via background bridge.';
        });
      }
      return reply;
    } on TimeoutException {
      // The prompt may already have been sent to the website; do not resend.
      rethrow;
    } on BridgeRequestException {
      // The prompt was already handed to the site; resending through the
      // visible view would duplicate the user's message.
      rethrow;
    } catch (e) {
      debugPrint('Headless bridge failed: $e — falling back to visible WebView');
      if (mounted) {
        setState(() {
          _bgReady = false;
          _bgLoggedIn = false;
          _bgStatus = 'Background bridge error: $e';
        });
      }
      return _sendViaVisibleAndWait(prompt, timeout: timeout);
    }
  }

  /// Foreground fallback used only if the native background bridge fails.
  Future<String> _sendViaVisibleAndWait(String prompt, {required Duration timeout}) async {
    final before = List<ChatMessage>.from(_messages);
    final beforeLastAssistant = _lastAssistantText(before);

    await _sendToWebsiteVisible(prompt);
    await Future<void>.delayed(const Duration(milliseconds: 1200));

    final deadline = DateTime.now().add(timeout);
    String lastSeen = '';
    int stableTicks = 0;

    while (DateTime.now().isBefore(deadline)) {
      try {
        await _controller
            .runJavaScript(BridgeScripts.requestState())
            .timeout(const Duration(seconds: 8));
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 900));

      final currentAssistant = _lastAssistantText(_messages);
      if (currentAssistant.isNotEmpty && currentAssistant != beforeLastAssistant) {
        if (currentAssistant == lastSeen) {
          stableTicks++;
        } else {
          lastSeen = currentAssistant;
          stableTicks = 0;
        }
        if (stableTicks >= 2) {
          return currentAssistant;
        }
      }
    }

    final finalAssistant = _lastAssistantText(_messages);
    if (finalAssistant.isNotEmpty && finalAssistant != beforeLastAssistant) {
      return finalAssistant;
    }
    throw TimeoutException('Timed out waiting for AI reply from notrack.ai');
  }

  String _lastAssistantText(List<ChatMessage> messages) {
    for (var i = messages.length - 1; i >= 0; i--) {
      final m = messages[i];
      if (m.role == 'assistant' && m.text.trim().isNotEmpty) {
        return m.text.trim();
      }
    }
    return '';
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _keepAliveTimer?.cancel();
    _apiServer.stop();
    _headless.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bgConnected = _bgReady && _bgLoggedIn;
    return Scaffold(
      appBar: AppBar(
        title: const Text('NoTrack Bridge'),
        actions: [
          IconButton(
            tooltip: 'API Server',
            onPressed: _openServerScreen,
            icon: Icon(_serverRunning ? Icons.dns : Icons.dns_outlined),
          ),
          IconButton(
            tooltip: 'Refresh bridge',
            onPressed: _refreshBridge,
            icon: const Icon(Icons.sync),
          ),
          IconButton(
            tooltip: _showWebView ? 'Open chat UI' : 'Open website',
            onPressed: _showWebView ? _openChatUi : _openWebsite,
            icon: Icon(_showWebView ? Icons.chat_bubble_outline : Icons.public),
          ),
        ],
      ),
      body: Column(
        children: [
          Material(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    bgConnected ? Icons.cloud_done : (_headless.isRunning ? Icons.cloud_queue : Icons.cloud_off),
                    size: 18,
                    color: bgConnected
                        ? Colors.green
                        : (_headless.isRunning ? Colors.orange : Colors.grey),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _status,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _bgStatus,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: bgConnected ? Colors.green.shade700 : null,
                                fontWeight: bgConnected ? FontWeight.w600 : null,
                              ),
                        ),
                      ],
                    ),
                  ),
                  if (_loading)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                Offstage(
                  offstage: !_showWebView,
                  child: WebViewWidget(controller: _controller),
                ),
                Offstage(
                  offstage: _showWebView,
                  child: ChatScreen(
                    messages: _messages,
                    onSend: _sendToWebsite,
                    onOpenWebsite: _openWebsite,
                    onRefresh: _refreshBridge,
                    lastBridgeRaw: _lastBridgeRaw,
                  ),
                ),
              ],
            ),
          ),
          if (_showWebView && _loggedInHint)
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _openChatUi,
                    icon: const Icon(Icons.chat),
                    label: const Text('Login done? Open app chat UI'),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _sendToWebsite(String text) async {
    if (mounted) {
      setState(() {
        _messages.add(ChatMessage(role: 'user', text: text, localOnly: true));
        _status = 'Sending to notrack.ai...';
      });
    }
    try {
      await sendPromptAndWaitReply(text);
      if (mounted) {
        setState(() {
          _status = 'AI replied via bridge.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = 'Send failed: $e';
        });
      }
    }
  }
}
