import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../lib/models/chat_message.dart';
import '../../lib/services/bridge_service.dart';
import 'cdp.dart';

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

/// Drives notrack.ai inside a headless Chromium over the DevTools protocol.
///
/// This replaces the Android WebView of the Flutter app: the browser runs as a
/// plain process in Termux, so no app UI is ever needed.
class ChromiumBridge {
  ChromiumBridge({
    required this.chromiumPath,
    required this.debugPort,
    required this.userDataDir,
    required this.url,
    required this.userAgent,
  });

  final String chromiumPath;
  final int debugPort;
  final String userDataDir;
  final String url;
  final String userAgent;

  Process? _process;
  CdpConnection? _cdp;
  bool _started = false;
  bool _ready = false;
  String _lastError = '';
  String _lastPollSummary = '';
  BridgeSnapshot? _lastSnapshot;
  final List<String> _logs = [];
  final List<String> _chromiumLogs = [];
  final String _installScript = BridgeScripts.installObserver(headless: true);

  bool get isRunning => _started;
  bool get isReady => _ready;
  bool get isLoggedIn => _lastSnapshot?.loggedIn ?? false;
  String get lastError => _lastError;
  BridgeSnapshot? get lastSnapshot => _lastSnapshot;
  List<String> get logs => List.unmodifiable(_logs);

  void _log(String message) {
    final stamp = DateTime.now().toIso8601String();
    _logs.add('$stamp $message');
    if (_logs.length > 300) _logs.removeRange(0, _logs.length - 300);
    // ignore: avoid_print
    print('[bridge] $message');
  }

  void _pushChromiumLog(String chunk) {
    for (final line in const LineSplitter().convert(chunk)) {
      if (line.trim().isEmpty) continue;
      _chromiumLogs.add(line);
      if (_chromiumLogs.length > 200) _chromiumLogs.removeAt(0);
    }
  }

  Future<void> start() async {
    if (_started && _cdp != null && !_cdp!.isClosed) return;
    try {
      await _launchIfNeeded();
      await _connect();
      await _navigateAndInstall();
      _started = true;
      _lastError = '';
    } catch (e) {
      _started = false;
      _lastError = e.toString();
      _log('start error: $e');
      rethrow;
    }
  }

  Future<void> _launchIfNeeded() async {
    if (await _debugEndpointAlive()) return;
    Directory(userDataDir).createSync(recursive: true);
    final args = <String>[
      '--headless=new',
      '--no-sandbox',
      '--disable-gpu',
      '--disable-dev-shm-usage',
      '--remote-debugging-port=$debugPort',
      '--remote-debugging-address=127.0.0.1',
      '--user-data-dir=$userDataDir',
      '--user-agent=$userAgent',
      '--no-first-run',
      '--no-default-browser-check',
      // Headless pages are always "backgrounded": keep timers and the
      // renderer at full speed so the site streams replies normally.
      '--disable-background-timer-throttling',
      '--disable-backgrounding-occluded-windows',
      '--disable-renderer-backgrounding',
      '--disable-features=Translate,MediaRouter,OptimizationHints,CalculateNativeWinOcclusion',
      '--disable-blink-features=AutomationControlled',
      '--window-size=412,915',
      '--lang=en-US',
      'about:blank',
    ];
    _log('launching chromium (debug port $debugPort)');
    final proc = await Process.start(chromiumPath, args);
    _process = proc;
    proc.stdout.transform(utf8.decoder).listen(_pushChromiumLog);
    proc.stderr.transform(utf8.decoder).listen(_pushChromiumLog);
    unawaited(proc.exitCode.then((code) {
      _log('chromium exited with $code');
      if (identical(_process, proc)) _process = null;
      _cdp = null;
      _started = false;
    }));
    final deadline = DateTime.now().add(const Duration(seconds: 45));
    while (DateTime.now().isBefore(deadline)) {
      if (await _debugEndpointAlive()) return;
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    throw StateError('Chromium debug port $debugPort did not open');
  }

  Future<bool> _debugEndpointAlive() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$debugPort/json/version'))
          .timeout(const Duration(seconds: 3));
      final res = await req.close().timeout(const Duration(seconds: 3));
      await res.drain<void>();
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _connect() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    List<dynamic> targets;
    try {
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$debugPort/json/list'))
          .timeout(const Duration(seconds: 5));
      final res = await req.close().timeout(const Duration(seconds: 5));
      final body = await res.transform(utf8.decoder).join();
      targets = jsonDecode(body) as List;
    } finally {
      client.close(force: true);
    }
    Map<dynamic, dynamic>? page;
    for (final t in targets) {
      if (t is Map && t['type'] == 'page') {
        page = t;
        break;
      }
    }
    if (page == null) throw StateError('No Chromium page target found');
    final wsUrl = page['webSocketDebuggerUrl'] as String;
    final cdp = await CdpConnection.connect(wsUrl);
    _cdp = cdp;
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    _log('CDP connected to ${page['url']}');
  }

  Future<void> _navigateAndInstall() async {
    final cdp = _cdp!;
    var href = '';
    try {
      href = await cdp.evaluate('location.href');
    } catch (_) {}
    if (!href.startsWith('https://notrack.ai')) {
      _log('navigating to $url');
      await cdp.send('Page.navigate', {'url': url});
    }
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    var complete = false;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final state = await cdp.evaluate('document.readyState');
        if (state == 'complete') {
          complete = true;
          break;
        }
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (!complete) {
      throw StateError('Page did not finish loading: $url');
    }
    await cdp.evaluate(_installScript);
    _log('page ready: $url');
  }

  Future<void> reload() async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) {
      await start();
      return;
    }
    _ready = false;
    try {
      await cdp.send('Page.reload');
      _log('reload requested');
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        try {
          if (await cdp.evaluate('document.readyState') == 'complete') break;
        } catch (_) {}
      }
      await cdp.evaluate(_installScript);
      _log('reload finished');
    } catch (e) {
      _lastError = e.toString();
      _log('reload error: $e');
    }
  }

  Future<String> _eval(String script) async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) {
      throw StateError('Chromium bridge is not connected');
    }
    return cdp.evaluate(script);
  }

  /// Evaluates an arbitrary script. Never throws (used by diagnostics).
  Future<String> evalRaw(String script) async {
    try {
      return await _eval(script);
    } catch (e) {
      return 'EVAL_ERROR: $e';
    }
  }

  Future<BridgeSnapshot> snapshot() async {
    if (!_started) throw StateError('Chromium bridge is not running');
    final raw = await _eval(BridgeScripts.snapshot());
    if (raw.trim().isEmpty || raw.trim() == 'null') {
      throw StateError('not_ready');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) {
      throw StateError('Bad snapshot: $e');
    }
    if (decoded is! Map) throw StateError('Bad snapshot');
    final map = Map<String, dynamic>.from(decoded);
    if (map['ok'] == false) {
      throw StateError('Bridge script error: ${map['error']}');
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

  Future<Map<String, dynamic>> debugInfo() async {
    final out = <String, dynamic>{
      'running': _started,
      'ready': _ready,
      'loggedIn': isLoggedIn,
      'lastError': _lastError,
      'lastSnapshot': _lastSnapshot?.toDebugMap(),
      'cdpConnected': _cdp != null && !_cdp!.isClosed,
      'chromiumRunning': _process != null,
      'logs': logs,
      'chromiumLogs': _chromiumLogs,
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

  Future<BridgeSnapshot> waitUntilReady(
      {Duration timeout = const Duration(seconds: 40)}) async {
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
        lastProblem = 'chat input not found (url=${snap.url}, title=${snap.title})';
      } catch (e) {
        lastProblem = e.toString();
        try {
          await _eval(_installScript);
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
    final url = lastSnap == null ? '' : ' [url=${lastSnap.url}]';
    throw StateError('Chromium bridge not ready: $lastProblem$url');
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
    _log('still busy after stop; reloading');
    await reload();
    return waitUntilReady();
  }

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

  Future<String> sendAndWait(String prompt,
      {Duration timeout = const Duration(seconds: 180)}) async {
    await start();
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
        throw StateError('Failed to send message to notrack.ai: $err. $summary');
      }
    }
    final fitted = sendResult['sentText'];
    if (fitted is String && fitted.isNotEmpty && fitted != prompt) {
      _log('prompt fitted to site limit (${prompt.length} -> ${fitted.length} chars)');
      prompt = fitted;
    }
    _log('message sent (${prompt.length} chars)');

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
      final summary =
          'ready=${cur.hasInput} busy=${cur.busy} msgs=${cur.messages.length} errs=${cur.errors.length} url=${cur.url}';
      if (summary != _lastPollSummary) {
        _lastPollSummary = summary;
        _log('poll: $summary');
      }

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
        throw StateError('notrack.ai returned an error: ${newErrors.join(" | ")}');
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
    throw StateError(
        'Timed out after ${timeout.inSeconds}s waiting for notrack.ai reply '
        '($lastProblem; $state).');
  }

  List<String> _newErrors(List<String> baseline, List<String> current) {
    if (current.length <= baseline.length) return const [];
    return current.sublist(baseline.length);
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

  Future<List<int>> screenshot() async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) {
      throw StateError('Chromium bridge is not connected');
    }
    return cdp.screenshot(format: 'jpeg', quality: 70);
  }

  Future<void> click(double x, double y) async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) throw StateError('Not connected');
    await cdp.click(x, y);
  }

  Future<void> typeText(String text) async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) throw StateError('Not connected');
    await cdp.insertText(text);
  }

  Future<void> pressKey(String key, {List<String> modifiers = const []}) async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) throw StateError('Not connected');
    await cdp.pressKey(key, modifiers: modifiers);
  }

  Future<void> scroll(double x, double y, double deltaY) async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) throw StateError('Not connected');
    await cdp.scroll(x, y, deltaY);
  }

  Future<void> navigate(String targetUrl) async {
    final cdp = _cdp;
    if (cdp == null || cdp.isClosed) throw StateError('Not connected');
    await cdp.send('Page.navigate', {'url': targetUrl});
    _log('navigate: $targetUrl');
  }

  Future<void> stop() async {
    _started = false;
    _ready = false;
    final cdp = _cdp;
    _cdp = null;
    if (cdp != null) await cdp.close();
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        proc.kill();
      } catch (_) {}
    }
    _log('stopped');
  }
}
