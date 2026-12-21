import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Minimal Chrome DevTools Protocol client over a page WebSocket.
class CdpConnection {
  CdpConnection._(this._ws);

  final WebSocket _ws;
  int _nextId = 1;
  bool _closed = false;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final List<void Function(Map<String, dynamic> event)> _eventListeners = [];

  static Future<CdpConnection> connect(String wsUrl) async {
    final ws = await WebSocket.connect(wsUrl);
    final conn = CdpConnection._(ws);
    ws.listen(
      conn._onData,
      onDone: conn._onDone,
      onError: (_) => conn._onDone(),
      cancelOnError: true,
    );
    return conn;
  }

  bool get isClosed => _closed;

  void _onData(dynamic data) {
    Map<String, dynamic> map;
    try {
      map = jsonDecode(data.toString()) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final id = map['id'];
    if (id is int) {
      final completer = _pending.remove(id);
      if (completer == null || completer.isCompleted) return;
      final error = map['error'];
      if (error != null) {
        completer.completeError(StateError('CDP error: $error'));
      } else {
        completer.complete(
            (map['result'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{});
      }
    } else {
      for (final listener in List.of(_eventListeners)) {
        try {
          listener(map);
        } catch (_) {}
      }
    }
  }

  void _onDone() {
    if (_closed) return;
    _closed = true;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('CDP connection closed'));
    }
    _pending.clear();
  }

  void onEvent(void Function(Map<String, dynamic> event) listener) {
    _eventListeners.add(listener);
  }

  Future<Map<String, dynamic>> send(String method,
      [Map<String, dynamic>? params]) {
    if (_closed) {
      return Future.error(StateError('CDP connection closed'));
    }
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _ws.add(jsonEncode({
      'id': id,
      'method': method,
      if (params != null) 'params': params,
    }));
    return completer.future.timeout(const Duration(seconds: 60),
        onTimeout: () {
      _pending.remove(id);
      throw TimeoutException('CDP $method timed out');
    });
  }

  /// Evaluates [expression] in the page and returns its value as a string.
  /// Objects/arrays are returned as JSON.
  Future<String> evaluate(String expression,
      {bool returnByValue = true, bool awaitPromise = false}) async {
    final result = await send('Runtime.evaluate', {
      'expression': expression,
      'returnByValue': returnByValue,
      'awaitPromise': awaitPromise,
      'userGesture': true,
      'allowUnsafeEvalBlockedByCSP': true,
    });
    final exception = result['exceptionDetails'];
    if (exception != null) {
      throw StateError('JS exception: $exception');
    }
    final value = (result['result'] as Map?)?['value'];
    if (value == null) return '';
    if (value is String) return value;
    return jsonEncode(value);
  }

  Future<void> close() async {
    _onDone();
    try {
      await _ws.close();
    } catch (_) {}
  }
}
