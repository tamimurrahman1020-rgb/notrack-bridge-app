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

  Future<List<int>> screenshot({String format = 'png', int quality = 70}) async {
    final params = <String, dynamic>{'format': format};
    if (format == 'jpeg') params['quality'] = quality;
    final result = await send('Page.captureScreenshot', params);
    final data = (result['data'] ?? '').toString();
    if (data.isEmpty) return const <int>[];
    return base64Decode(data);
  }

  Future<void> click(double x, double y, {String button = 'left'}) async {
    for (final type in const ['mousePressed', 'mouseReleased']) {
      await send('Input.dispatchMouseEvent', {
        'type': type,
        'x': x,
        'y': y,
        'button': button,
        'clickCount': 1,
      });
    }
  }

  Future<void> scroll(double x, double y, double deltaY,
      {double deltaX = 0}) async {
    await send('Input.dispatchMouseEvent', {
      'type': 'mouseWheel',
      'x': x,
      'y': y,
      'deltaX': deltaX,
      'deltaY': deltaY,
    });
  }

  Future<void> insertText(String text) async {
    await send('Input.insertText', {'text': text});
  }

  Future<void> pressKey(String key, {List<String> modifiers = const []}) async {
    int mod = 0;
    for (final m in modifiers) {
      switch (m.toLowerCase()) {
        case 'alt':
          mod |= 1;
        case 'ctrl':
        case 'control':
          mod |= 2;
        case 'meta':
        case 'cmd':
          mod |= 4;
        case 'shift':
          mod |= 8;
      }
    }
    final keyDef = _keyDefs[key] ?? {'key': key, 'text': key.length == 1 ? key : null};
    final down = <String, dynamic>{
      'type': 'keyDown',
      'key': keyDef['key'],
      'modifiers': mod,
    };
    if (keyDef['code'] != null) down['code'] = keyDef['code'];
    if (keyDef['keyCode'] != null) {
      down['windowsVirtualKeyCode'] = keyDef['keyCode'];
      down['nativeVirtualKeyCode'] = keyDef['keyCode'];
    }
    if (keyDef['text'] != null) down['text'] = keyDef['text'];
    await send('Input.dispatchKeyEvent', down);
    final up = Map<String, dynamic>.from(down);
    up['type'] = 'keyUp';
    up.remove('text');
    await send('Input.dispatchKeyEvent', up);
  }

  static const Map<String, Map<String, dynamic>> _keyDefs = {
    'Enter': {'key': 'Enter', 'code': 'Enter', 'keyCode': 13, 'text': '\r'},
    'Backspace': {'key': 'Backspace', 'code': 'Backspace', 'keyCode': 8},
    'Tab': {'key': 'Tab', 'code': 'Tab', 'keyCode': 9},
    'Escape': {'key': 'Escape', 'code': 'Escape', 'keyCode': 27},
    'ArrowLeft': {'key': 'ArrowLeft', 'code': 'ArrowLeft', 'keyCode': 37},
    'ArrowUp': {'key': 'ArrowUp', 'code': 'ArrowUp', 'keyCode': 38},
    'ArrowRight': {'key': 'ArrowRight', 'code': 'ArrowRight', 'keyCode': 39},
    'ArrowDown': {'key': 'ArrowDown', 'code': 'ArrowDown', 'keyCode': 40},
    'Delete': {'key': 'Delete', 'code': 'Delete', 'keyCode': 46},
    'Space': {'key': ' ', 'code': 'Space', 'keyCode': 32, 'text': ' '},
  };

  Future<void> close() async {
    _onDone();
    try {
      await _ws.close();
    } catch (_) {}
  }
}
