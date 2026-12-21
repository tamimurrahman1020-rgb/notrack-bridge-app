import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models/chat_message.dart';
import '../services/bridge_runtime.dart';
import '../services/bridge_service.dart';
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
  String _lastBridgeRaw = '';

  final BridgeRuntime _rt = BridgeRuntime.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _rt.addListener(_onRuntimeChanged);
    _rt.visibleDebugProvider = _visibleDebugInfo;
    _rt.visibleTick = _visibleTick;
    _rt.visibleSender = _sendViaVisibleAndWait;

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _loading = true;
            });
            _rt.setStatus('Loading page...');
          },
          onPageFinished: (_) async {
            if (!mounted) return;
            setState(() {
              _loading = false;
            });
            _rt.setStatus('Page loaded. Login if needed, then open chat UI.');
            await _controller.runJavaScript(BridgeScripts.installObserver());
            await _controller.runJavaScript(BridgeScripts.requestState());
          },
          onWebResourceError: (error) {
            if (!mounted) return;
            setState(() {
              _loading = false;
            });
            _rt.setStatus('Load error: ${error.description}');
          },
        ),
      )
      ..addJavaScriptChannel(
        'Bridge',
        onMessageReceived: _onBridgeMessage,
      )
      ..loadRequest(Uri.parse(BridgeConfig.chatUrl));
    unawaited(_rt.bootstrap());
  }

  void _onRuntimeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_rt.serverRunning && !_rt.headless.isRunning) {
        unawaited(_rt.headless.start());
      }
    }
  }

  Future<Map<String, dynamic>> _visibleDebugInfo() async {
    try {
      final raw = await _controller
          .runJavaScriptReturningResult(BridgeScripts.debug())
          .timeout(const Duration(seconds: 8));
      return {'raw': _visibleRawToString(raw)};
    } catch (e) {
      return {'error': e.toString()};
    }
  }

  Future<void> _visibleTick() async {
    try {
      await _controller
          .runJavaScript(BridgeScripts.requestState())
          .timeout(const Duration(seconds: 5));
    } catch (_) {}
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
          });
        }
        _rt.setStatus(loggedIn
            ? 'Website ready. You can open the app chat interface.'
            : 'Please login on the website, then continue.');
        if (loggedIn && !wasLoggedIn) {
          // Let the visible WebView finish storing cookies, then reload the
          // background WebView so it picks up the logged-in session.
          Future<void>.delayed(const Duration(milliseconds: 900), () {
            if (mounted && _rt.headless.isRunning) {
              _rt.headless.reload();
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
        _rt.mergeMessages(list);
        if (mounted) setState(() {});
      } else if (type == 'ready') {
        _controller.runJavaScript(BridgeScripts.requestState());
      }
    } catch (_) {
      // ignore non-JSON messages
    }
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
        final exists =
            _rt.messages.any((e) => e.role == 'user' && e.text == text);
        if (!exists) {
          _rt.messages
              .add(ChatMessage(role: 'user', text: text, localOnly: true));
        }
      });
    }
    _rt.setStatus('Message sent (website view). Waiting for AI reply...');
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
    if (_rt.headless.isRunning) {
      await _rt.headless.reload();
    } else {
      await _rt.headless.start();
    }
  }

  void _openChatUi() {
    setState(() {
      _showWebView = false;
    });
    if (!_rt.headless.isRunning) {
      unawaited(_rt.headless.start());
    } else if (!_rt.headless.isLoggedIn) {
      unawaited(_rt.headless.reload());
    }
  }

  void _openWebsite() {
    setState(() {
      _showWebView = true;
    });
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

  Future<String> _localIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('10.') ||
              ip.startsWith('192.168.') ||
              ip.startsWith('172.')) {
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
          serverRunning: _rt.serverRunning,
          serverStatus: _rt.serverStatus,
          apiKey: _rt.apiKey,
          port: _rt.apiPort,
          localIp: ip,
          logs: _rt.apiServer.logs,
          backgroundStatus: _rt.bgStatus,
          onToggleServer: _rt.toggleServer,
          onRegenerateKey: _rt.regenerateApiKey,
          onPortChanged: _rt.updatePort,
          onRefresh: () async {
            await _refreshBridge();
            if (mounted) setState(() {});
          },
          onSetApiKey: _rt.setApiKey,
          onReconnectBackground: () async {
            await _rt.headless.reload();
            await Future<void>.delayed(const Duration(seconds: 5));
            return _rt.bgStatus;
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  /// Foreground fallback used only if the native background bridge fails
  /// while the UI (and therefore the visible WebView) is attached.
  Future<String> _sendViaVisibleAndWait(String prompt, Duration timeout) async {
    final before = List<ChatMessage>.from(_rt.messages);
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

      final currentAssistant = _lastAssistantText(_rt.messages);
      if (currentAssistant.isNotEmpty &&
          currentAssistant != beforeLastAssistant) {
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

    final finalAssistant = _lastAssistantText(_rt.messages);
    if (finalAssistant.isNotEmpty &&
        finalAssistant != beforeLastAssistant) {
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
    _rt.removeListener(_onRuntimeChanged);
    if (_rt.visibleDebugProvider == _visibleDebugInfo) {
      _rt.visibleDebugProvider = null;
    }
    if (_rt.visibleTick == _visibleTick) {
      _rt.visibleTick = null;
    }
    if (_rt.visibleSender == _sendViaVisibleAndWait) {
      _rt.visibleSender = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bgConnected = _rt.bgReady && _rt.bgLoggedIn;
    return Scaffold(
      appBar: AppBar(
        title: const Text('NoTrack Bridge'),
        actions: [
          IconButton(
            tooltip: 'API Server',
            onPressed: _openServerScreen,
            icon: Icon(_rt.serverRunning ? Icons.dns : Icons.dns_outlined),
          ),
          IconButton(
            tooltip: 'Refresh bridge',
            onPressed: _refreshBridge,
            icon: const Icon(Icons.sync),
          ),
          IconButton(
            tooltip: _showWebView ? 'Open chat UI' : 'Open website',
            onPressed: _showWebView ? _openChatUi : _openWebsite,
            icon: Icon(
                _showWebView ? Icons.chat_bubble_outline : Icons.public),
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
                    bgConnected
                        ? Icons.cloud_done
                        : (_rt.headless.isRunning
                            ? Icons.cloud_queue
                            : Icons.cloud_off),
                    size: 18,
                    color: bgConnected
                        ? Colors.green
                        : (_rt.headless.isRunning
                            ? Colors.orange
                            : Colors.grey),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _rt.status,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _rt.bgStatus,
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(
                                color:
                                    bgConnected ? Colors.green.shade700 : null,
                                fontWeight:
                                    bgConnected ? FontWeight.w600 : null,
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
                    messages: _rt.messages,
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
        _rt.messages
            .add(ChatMessage(role: 'user', text: text, localOnly: true));
      });
    }
    _rt.setStatus('Sending to notrack.ai...');
    try {
      await _rt.sendPromptAndWaitReply(text);
      if (mounted) {
        _rt.setStatus('AI replied via bridge.');
      }
    } catch (e) {
      if (mounted) {
        _rt.setStatus('Send failed: $e');
      }
    }
  }
}
