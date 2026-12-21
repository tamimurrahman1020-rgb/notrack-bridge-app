import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../models/chat_message.dart';
import 'bridge_service.dart';

class BridgeSnapshot {
  final bool loggedIn;
  final bool hasInput;
  final bool hasSend;
  final String url;
  final String title;
  final List<ChatMessage> messages;

  const BridgeSnapshot({
    required this.loggedIn,
    required this.hasInput,
    required this.hasSend,
    required this.url,
    required this.title,
    required this.messages,
  });
}

class _NotReadyException implements Exception {
  @override
  String toString() => 'not_ready';
}

/// Talks to the native invisible WebView (NativeBridge.kt).
///
/// The native WebView lives outside the Flutter widget tree, so it keeps
/// running (and keeps its notrack.ai chat session) when the Flutter UI is in
/// the background. All reads/writes use `evaluateJavascript` polled from Dart.
class HeadlessBridge {
  static const MethodChannel _channel =
      MethodChannel('notrack_bridge/native_bridge');

  final List<String> _logs = [];
  final String _installScript = BridgeScripts.installObserver(headless: true);

  bool _started = false;
  bool _ready = false;
  bool _starting = false;
  Future<void>? _startFuture;
  String _lastError = '';
  Timer? _pollTimer;
  BridgeSnapshot? _lastSnapshot;
  DateTime? _lastReloadAt;

  void Function(BridgeSnapshot snapshot)? onSnapshot;
  void Function(String status)? onStatus;

  bool get isRunning => _started;
  bool get isReady => _ready;
  bool get isLoggedIn => _lastSnapshot?.loggedIn ?? false;
  String get lastError => _lastError;
  BridgeSnapshot? get lastSnapshot => _lastSnapshot;
  List<String> get logs => List.unmodifiable(_logs);

  void _log(String message) {
    final stamp = DateTime.now().toIso8601String();
    _logs.add('$stamp $message');
    if (_logs.length > 100) _logs.removeRange(0, _logs.length - 100);
    // ignore: avoid_print
    print('[HeadlessBridge] $message');
  }

  Future<void> start({bool force = false}) async {
    if (force) {
      await reload();
      return;
    }
    if (_started) return;
    final existing = _startFuture;
    if (existing != null) return existing;
    final f = _doStart();
    _startFuture = f;
    try {
      await f;
    } finally {
      _startFuture = null;
    }
  }

  Future<void> _doStart() async {
    if (_starting) return;
    _starting = true;
    try {
      final ok = await _channel.invokeMethod<bool>('start', {
        'url': BridgeConfig.chatUrl,
        'installScript': _installScript,
      }).timeout(const Duration(seconds: 15));
      _started = ok == true;
      _ready = false;
      _lastError = '';
      _log(_started
          ? 'native background webview started'
          : 'native bridge start returned false');
      if (_started) {
        onStatus?.call('Background bridge starting...');
        _startPolling();
      } else {
        _lastError = 'Native background bridge unavailable';
        onStatus?.call('Background bridge unavailable');
      }
    } on MissingPluginException {
      _started = false;
      _lastError = 'Native bridge channel not available';
      _log(_lastError);
    } on TimeoutException {
      _started = false;
      _lastError = 'Background bridge start timed out';
      _log(_lastError);
    } catch (e) {
      _started = false;
      _lastError = e.toString();
      _log('start error: $e');
    } finally {
      _starting = false;
    }
  }

  Future<void> reload() async {
    if (!_started) {
      await start();
      return;
    }
    _ready = false;
    _lastReloadAt = DateTime.now();
    try {
      await _channel.invokeMethod('reload').timeout(const Duration(seconds: 10));
      _log('reload requested');
      onStatus?.call('Reloading background bridge...');
    } catch (e) {
      _lastError = e.toString();
      _log('reload error: $e');
    }
  }

  Future<void> stop() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    _started = false;
    _ready = false;
    _lastSnapshot = null;
    try {
      await _channel.invokeMethod('stop').timeout(const Duration(seconds: 5));
    } catch (_) {}
    _log('stopped');
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _pollOnce();
    });
    _pollOnce();
  }

  Future<void> _pollOnce() async {
    if (!_started) return;
    try {
      final snap = await snapshot();
      _ready = true;
      _lastError = '';
      _lastSnapshot = snap;
      onSnapshot?.call(snap);
      onStatus?.call(snap.loggedIn
          ? 'Background bridge connected'
          : 'Background bridge loaded (login needed)');
    } on _NotReadyException {
      _ready = false;
      try {
        await _eval(_installScript);
      } catch (_) {}
    } catch (e) {
      _ready = false;
      _lastError = e.toString();
    }
  }

  Future<String> _eval(String script) async {
    final raw = await _channel
        .invokeMethod('eval', {'script': script})
        .timeout(const Duration(seconds: 20));
    return _unwrapJsString(raw);
  }

  Future<BridgeSnapshot> snapshot() async {
    if (!_started) throw StateError('Background bridge is not running');
    final raw = await _eval(BridgeScripts.snapshot());
    if (raw.trim().isEmpty || raw.trim() == 'null') {
      throw _NotReadyException();
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) {
      throw StateError('Bad snapshot from background bridge: $e');
    }
    if (decoded is! Map) {
      throw StateError('Bad snapshot from background bridge');
    }
    final map = Map<String, dynamic>.from(decoded);
    if (map['ok'] == false) {
      final err = (map['error'] ?? 'unknown').toString();
      if (err == 'not_ready') throw _NotReadyException();
      throw StateError('Bridge script error: $err');
    }
    final messages = (map['messages'] as List? ?? [])
        .whereType<Map>()
        .map((m) => ChatMessage(
              role: (m['role'] ?? 'unknown').toString(),
              text: (m['text'] ?? '').toString(),
            ))
        .where((m) => m.text.trim().isNotEmpty)
        .toList();
    return BridgeSnapshot(
      loggedIn: map['loggedIn'] == true,
      hasInput: map['hasInput'] == true,
      hasSend: map['hasSend'] == true,
      url: (map['url'] ?? '').toString(),
      title: (map['title'] ?? '').toString(),
      messages: messages,
    );
  }

  String _unwrapJsString(dynamic raw) {
    var v = raw;
    if (v is Map || v is List) return jsonEncode(v);
    for (var i = 0; i < 2 && v is String; i++) {
      try {
        final d = jsonDecode(v);
        if (d is String) {
          v = d;
          continue;
        }
        if (d == null) return '';
        if (d is Map || d is List) return jsonEncode(d);
        return d.toString();
      } catch (_) {
        break;
      }
    }
    return v is String ? v : (v?.toString() ?? '');
  }

  Future<BridgeSnapshot> waitUntilReady(
      {Duration timeout = const Duration(seconds: 25)}) async {
    final deadline = DateTime.now().add(timeout);
    String lastProblem = 'not ready';
    while (DateTime.now().isBefore(deadline)) {
      try {
        final snap = await snapshot();
        if (snap.hasInput) {
          _ready = true;
          _lastSnapshot = snap;
          return snap;
        }
        lastProblem = snap.loggedIn
            ? 'chat input not found on page'
            : 'not logged in to notrack.ai';
      } on _NotReadyException {
        lastProblem = 'page still loading';
        try {
          await _eval(_installScript);
        } catch (_) {}
      } catch (e) {
        lastProblem = e.toString();
      }
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
    throw StateError(
        'Background bridge not ready: $lastProblem. Open NoTrack Bridge, log in on notrack.ai, then tap "Reconnect background bridge".');
  }

  Future<String> sendAndWait(String prompt,
      {Duration timeout = const Duration(seconds: 180)}) async {
    await start();
    if (!_started) {
      throw StateError('Background bridge is not available: $_lastError');
    }
    var snap = await waitUntilReady();
    if (!snap.loggedIn) {
      // The visible WebView may have logged in after the background WebView
      // loaded; reload once to pick up fresh cookies.
      final lastReload = _lastReloadAt;
      if (lastReload == null ||
          DateTime.now().difference(lastReload) > const Duration(seconds: 10)) {
        await reload();
        snap = await waitUntilReady();
      }
    }

    final beforeMessages = snap.messages;
    final baselineCount = beforeMessages.length;
    final baselineAssistant = _lastAssistantText(beforeMessages);

    final sendRaw = await _eval(BridgeScripts.sendMessage(prompt));
    bool sent = false;
    String sendError = '';
    try {
      final decoded = jsonDecode(sendRaw);
      if (decoded is Map) {
        sent = decoded['ok'] == true;
        sendError = (decoded['error'] ?? '').toString();
      }
    } catch (_) {
      sendError = 'invalid response';
    }
    if (!sent) {
      throw StateError(
          'Failed to send message to notrack.ai chat: ${sendError.isEmpty ? 'unknown error' : sendError}');
    }
    _log('message sent to background webview (${prompt.length} chars)');

    final deadline = DateTime.now().add(timeout);
    String lastSeen = '';
    int stableTicks = 0;
    var sawSnapshot = false;

    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      BridgeSnapshot cur;
      try {
        cur = await snapshot();
      } catch (e) {
        continue;
      }
      _lastSnapshot = cur;
      _ready = true;
      sawSnapshot = true;
      onSnapshot?.call(cur);

      final candidate = _findNewAssistantReply(
          cur.messages, baselineCount, baselineAssistant);
      if (candidate.isNotEmpty) {
        if (candidate == lastSeen) {
          stableTicks++;
        } else {
          lastSeen = candidate;
          stableTicks = 0;
        }
        if (stableTicks >= 2) {
          _log('reply received (${candidate.length} chars)');
          return candidate;
        }
      }
    }

    if (lastSeen.isNotEmpty) return lastSeen;
    if (!sawSnapshot) {
      throw StateError(
          'Lost connection to the background bridge while waiting for a reply.');
    }
    throw TimeoutException('Timed out waiting for AI reply from notrack.ai');
  }

  String _findNewAssistantReply(
      List<ChatMessage> messages, int baselineCount, String baselineAssistant) {
    for (var i = messages.length - 1; i >= baselineCount && i >= 0; i--) {
      final m = messages[i];
      if (m.role == 'assistant' && m.text.trim().isNotEmpty) {
        return m.text.trim();
      }
    }
    final last = _lastAssistantText(messages);
    if (last.isNotEmpty && last != baselineAssistant) return last;
    return '';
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
}
