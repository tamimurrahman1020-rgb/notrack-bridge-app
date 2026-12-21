import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../models/chat_message.dart';
import 'bridge_service.dart';

class BridgeSnapshot {
  final bool loggedIn;
  final bool hasInput;
  final bool hasSend;
  final bool busy;
  final String url;
  final String title;
  final List<ChatMessage> messages;
  final List<String> errors;

  const BridgeSnapshot({
    required this.loggedIn,
    required this.hasInput,
    required this.hasSend,
    this.busy = false,
    required this.url,
    required this.title,
    required this.messages,
    this.errors = const [],
  });

  Map<String, dynamic> toDebugMap() => {
        'loggedIn': loggedIn,
        'hasInput': hasInput,
        'hasSend': hasSend,
        'busy': busy,
        'url': url,
        'title': title,
        'messageCount': messages.length,
        'lastMessages': messages
            .skip(messages.length > 4 ? messages.length - 4 : 0)
            .map((m) => {'role': m.role, 'text': _short(m.text)})
            .toList(),
        'errors': errors,
      };

  static String _short(String s) =>
      s.length <= 300 ? s : '${s.substring(0, 300)}...(${s.length} chars)';
}

/// Thrown when the background bridge itself is not usable (not started, page
/// not ready, channel failure). The caller may fall back to the visible view.
class BridgeUnavailableException implements Exception {
  final String message;
  BridgeUnavailableException(this.message);
  @override
  String toString() => message;
}

/// Thrown when the page was reached but the site rejected the message or did
/// not answer. The prompt may already have been sent, so callers must not
/// blindly resend it through another WebView.
class BridgeRequestException implements Exception {
  final String message;
  BridgeRequestException(this.message);
  @override
  String toString() => message;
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
  String _lastPollSummary = '';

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
    if (_logs.length > 150) _logs.removeRange(0, _logs.length - 150);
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
      _lastPollSummary = '';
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
    try {
      await _channel.invokeMethod('reload').timeout(const Duration(seconds: 10));
      _log('reload requested');
      onStatus?.call('Reloading background bridge...');
      // Wait for the new page to finish loading, otherwise the next snapshot
      // can still hit the old document that is about to be torn down.
      final deadline = DateTime.now().add(const Duration(seconds: 25));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        try {
          final st = await _channel
              .invokeMethod('status')
              .timeout(const Duration(seconds: 3));
          if (st is Map && st['loaded'] == true) {
            _log('reload finished');
            break;
          }
        } catch (_) {}
      }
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
      _ready = snap.hasInput;
      _lastError = '';
      _lastSnapshot = snap;
      onSnapshot?.call(snap);
      final summary =
          'ready=${snap.hasInput} busy=${snap.busy} msgs=${snap.messages.length} '
          'errs=${snap.errors.length} url=${snap.url}';
      if (summary != _lastPollSummary) {
        _lastPollSummary = summary;
        _log('poll: $summary');
      }
      onStatus?.call(snap.hasInput
          ? (snap.busy
              ? 'Background bridge connected (AI responding...)'
              : 'Background bridge connected (ready for OpenCode)')
          : 'Background bridge loaded — waiting for chat page');
    } on _NotReadyException {
      _ready = false;
      try {
        await _eval(_installScript);
      } catch (_) {}
    } catch (e) {
      _ready = false;
      _lastError = e.toString();
      if (_lastPollSummary != _lastError) {
        _lastPollSummary = _lastError;
        _log('poll error: $e');
      }
    }
  }

  Future<String> _eval(String script) async {
    final raw = await _channel
        .invokeMethod('eval', {'script': script})
        .timeout(const Duration(seconds: 20));
    return _unwrapJsString(raw);
  }

  /// Evaluates an arbitrary script in the background WebView. Used by the
  /// local diagnostics endpoint. Never throws.
  Future<String> evalRaw(String script) async {
    try {
      final raw = await _channel
          .invokeMethod('eval', {'script': script})
          .timeout(const Duration(seconds: 20));
      return _unwrapJsString(raw);
    } catch (e) {
      return 'EVAL_ERROR: $e';
    }
  }

  /// Verbose diagnostic state for the debugging endpoint.
  Future<Map<String, dynamic>> debugInfo() async {
    Map<String, dynamic> nativeStatus = {};
    try {
      final raw = await _channel
          .invokeMethod('status')
          .timeout(const Duration(seconds: 5));
      if (raw is Map) {
        nativeStatus = Map<String, dynamic>.from(raw);
      }
    } catch (e) {
      nativeStatus = {'error': e.toString()};
    }
    final out = <String, dynamic>{
      'running': isRunning,
      'ready': isReady,
      'loggedIn': isLoggedIn,
      'lastError': _lastError,
      'lastSnapshot': _lastSnapshot?.toDebugMap(),
      'nativeStatus': nativeStatus,
      'logs': logs,
    };
    try {
      final raw = await _eval(BridgeScripts.debug());
      if (raw.trim().isNotEmpty && raw.trim() != 'null') {
        try {
          out['page'] = jsonDecode(raw);
        } catch (_) {
          out['pageRaw'] = raw;
        }
      }
    } catch (e) {
      out['pageError'] = e.toString();
    }
    return out;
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
    final errors = (map['errors'] as List? ?? [])
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return BridgeSnapshot(
      loggedIn: map['loggedIn'] == true,
      hasInput: map['hasInput'] == true,
      hasSend: map['hasSend'] == true,
      busy: map['busy'] == true,
      url: (map['url'] ?? '').toString(),
      title: (map['title'] ?? '').toString(),
      messages: messages,
      errors: errors,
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
      {Duration timeout = const Duration(seconds: 20)}) async {
    try {
      return await _waitForReadyOnce(timeout);
    } on BridgeUnavailableException {
      // The page may have been loaded before the network/cookies were ready.
      // One reload is enough to recover in almost every case.
      if (!_started) rethrow;
      _log('not ready, reloading background page once');
      await reload();
      return _waitForReadyOnce(const Duration(seconds: 25));
    }
  }

  Future<BridgeSnapshot> _waitForReadyOnce(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    String lastProblem = 'not ready';
    BridgeSnapshot? lastSnap;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final snap = await snapshot();
        lastSnap = snap;
        if (snap.hasInput) {
          _ready = true;
          _lastSnapshot = snap;
          return snap;
        }
        lastProblem =
            'chat input not found on page (url=${snap.url}, title=${snap.title})';
      } on _NotReadyException {
        lastProblem = 'page still loading (helpers not installed yet)';
        try {
          await _eval(_installScript);
        } catch (_) {}
      } catch (e) {
        lastProblem = e.toString();
      }
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
    final url = lastSnap == null ? '' : ' [url=${lastSnap.url}]';
    throw BridgeUnavailableException(
        'Background bridge not ready: $lastProblem$url. Open NoTrack Bridge, '
        'wait for the notrack.ai chat page to load, then tap "Reconnect background bridge".');
  }

  Future<BridgeSnapshot> _ensureIdle(BridgeSnapshot snap) async {
    if (!snap.busy) return snap;
    _log('page is busy before sending; waiting up to 20s');
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      try {
        final cur = await snapshot();
        _lastSnapshot = cur;
        if (!cur.busy) return cur;
      } catch (_) {}
    }
    _log('page still busy; clicking stop on the website');
    try {
      await _eval(BridgeScripts.stop());
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    try {
      final cur = await snapshot();
      _lastSnapshot = cur;
      if (!cur.busy) return cur;
    } catch (_) {}
    _log('still busy after stop; reloading background bridge');
    await reload();
    return waitUntilReady();
  }

  Future<String> sendAndWait(String prompt,
      {Duration timeout = const Duration(seconds: 180)}) async {
    await start();
    if (!_started) {
      throw BridgeUnavailableException(
          'Background bridge is not available: ${_lastError.isEmpty ? "not started" : _lastError}');
    }
    var snap = await waitUntilReady();
    snap = await _ensureIdle(snap);

    final baselineCount = snap.messages.length;
    final baselineAssistant = _lastAssistantText(snap.messages);
    final baselineErrors = List<String>.from(snap.errors);

    Future<Map<String, dynamic>> trySend() async {
      final raw = await _eval(BridgeScripts.sendMessage(prompt));
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
      return {'ok': false, 'error': 'invalid_response: ${_truncate(raw, 160)}'};
    }

    var sendResult = await trySend();
    if (sendResult['ok'] != true) {
      _log('first send attempt failed: ${sendResult['error']}');
      await Future<void>.delayed(const Duration(milliseconds: 900));
      sendResult = await trySend();
    }
    if (sendResult['ok'] != true) {
      var err = (sendResult['error'] ?? 'unknown error').toString();
      // The site can ignore the submit while it is busy or an upload is in
      // progress; the text stays in the input field. Wait for the site to
      // become idle, then retry the send once (only if the text is still
      // pending in the input).
      if (err == 'site_ignored_submit' && await _inputHasPendingText()) {
        _log('site ignored submit; waiting for idle before retry');
        final idleDeadline = DateTime.now().add(const Duration(seconds: 30));
        while (DateTime.now().isBefore(idleDeadline)) {
          try {
            final cur = await snapshot();
            if (!cur.busy) break;
          } catch (_) {}
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        sendResult = await trySend();
        err = (sendResult['error'] ?? 'unknown error').toString();
      }
      if (sendResult['ok'] != true) {
        final summary = await _pageSummary();
        throw BridgeRequestException(
            'Failed to send message to notrack.ai chat: $err. $summary');
      }
    }
    final fitted = sendResult['sentText'];
    if (fitted is String && fitted.isNotEmpty && fitted != prompt) {
      _log('prompt fitted to site limit (${prompt.length} -> ${fitted.length} chars)');
      // The page shows the fitted text as the user message, so match replies
      // against what was actually sent.
      prompt = fitted;
    }
    _log('message sent to background webview (${prompt.length} chars)');

    final deadline = DateTime.now().add(timeout);
    String lastSeen = '';
    int stableTicks = 0;
    String lastProblem = 'no reply yet';
    BridgeSnapshot? lastCur;

    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      BridgeSnapshot cur;
      try {
        cur = await snapshot();
      } catch (e) {
        lastProblem = 'snapshot error: $e';
        continue;
      }
      _lastSnapshot = cur;
      _ready = cur.hasInput;
      lastCur = cur;
      onSnapshot?.call(cur);

      final newErrors = _newErrors(baselineErrors, cur.errors);
      final candidate =
          _findReply(cur.messages, prompt, baselineCount, baselineAssistant);
      if (candidate.isNotEmpty) {
        if (candidate == lastSeen) {
          stableTicks++;
        } else {
          lastSeen = candidate;
          stableTicks = 0;
          _log('reply candidate changed (${candidate.length} chars, busy=${cur.busy})');
        }
        if (stableTicks >= 2 && !cur.busy) {
          _log('reply received (${candidate.length} chars, busy=${cur.busy})');
          return candidate;
        }
        lastProblem = 'reply still changing / page busy';
      } else if (newErrors.isNotEmpty && !cur.busy) {
        _log('notrack.ai error shown: ${newErrors.join(" | ")}');
        throw BridgeRequestException(
            'notrack.ai returned an error: ${newErrors.join(" | ")}');
      } else {
        lastProblem = 'waiting for assistant message '
            '(msgs=${cur.messages.length}, busy=${cur.busy}, errors=${cur.errors.length})';
      }
    }

    if (lastSeen.isNotEmpty) {
      _log('timeout reached while reply was still streaming; returning last seen text');
      return lastSeen;
    }
    final c = lastCur;
    final state = c == null
        ? 'no snapshot received'
        : 'url=${c.url}, busy=${c.busy}, hasInput=${c.hasInput}, '
            'msgs=${c.messages.length}, errors=${c.errors.join(" | ")}';
    throw BridgeRequestException(
        'Timed out after ${timeout.inSeconds}s waiting for notrack.ai reply '
        '($lastProblem; $state).');
  }

  List<String> _newErrors(List<String> baseline, List<String> current) {
    if (current.length <= baseline.length) return const [];
    return current.sublist(baseline.length);
  }

  /// Whether the chat input still holds unsubmitted text (the site ignored
  /// the submit, e.g. while busy).
  Future<bool> _inputHasPendingText() async {
    try {
      final raw = await _eval(
          "(function(){const el=document.getElementById('field')||document.querySelector('textarea:not([readonly])');return el?(el.value||'').trim().length>0:false;})()");
      return raw.trim() == 'true';
    } catch (_) {
      return false;
    }
  }

  Future<String> _pageSummary() async {
    try {
      final cur = await snapshot();
      return '[page url=${cur.url}, hasInput=${cur.hasInput}, busy=${cur.busy}, '
          'msgs=${cur.messages.length}, errors=${cur.errors.join(" | ")}]';
    } catch (e) {
      return '[page state unavailable: $e]';
    }
  }

  String _truncate(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max)}...';

  String _findReply(List<ChatMessage> messages, String prompt, int baselineCount,
      String baselineAssistant) {
    final normPrompt = prompt.trim();
    if (normPrompt.isNotEmpty) {
      for (var i = messages.length - 1; i >= 0; i--) {
        final m = messages[i];
        if (m.role == 'user' && m.text.trim() == normPrompt) {
          for (var j = messages.length - 1; j > i; j--) {
            final a = messages[j];
            if (a.role == 'assistant' && a.text.trim().isNotEmpty) {
              return a.text.trim();
            }
          }
          return '';
        }
      }
    }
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
