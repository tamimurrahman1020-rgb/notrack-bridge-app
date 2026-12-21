import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef ChatHandler = Future<String> Function(String prompt, {Duration timeout});

class LocalApiServer {
  HttpServer? _server;
  String _apiKey = '';
  ChatHandler? _chatHandler;
  String modelName = 'notrack-web-bridge';
  final List<Map<String, dynamic>> _logs = [];

  /// Optional diagnostics hooks wired up by the UI. Both are only reachable
  /// after API-key authentication.
  Future<Map<String, dynamic>> Function()? debugProvider;
  Future<String> Function(String script)? evalHandler;

  /// Optional hooks for the web dashboard / remote browser control.
  Future<List<int>> Function()? screenshotProvider;
  Future<void> Function(Map<String, dynamic> action)? inputHandler;
  String dashboardTitle = 'NoTrack Bridge';

  bool get isRunning => _server != null;
  int? get port => _server?.port;
  List<Map<String, dynamic>> get logs => List.unmodifiable(_logs);

  void updateApiKey(String key) {
    _apiKey = key;
  }

  void updateChatHandler(ChatHandler? handler) {
    _chatHandler = handler;
  }

  Future<void> start({
    required int port,
    required String apiKey,
    required ChatHandler chatHandler,
  }) async {
    await stop();
    _apiKey = apiKey;
    _chatHandler = chatHandler;
    _server = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: true);
    // Keep long-running chat completions alive while waiting for notrack.ai.
    _server!.idleTimeout = const Duration(minutes: 15);
    _server!.listen(_handleRequest, onError: (Object e) {
      _addLog('server_error', {'error': e.toString()});
    });
    _addLog('started', {'port': port});
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) {
      await s.close(force: true);
      _addLog('stopped', {});
    }
  }

  void _addLog(String type, Map<String, dynamic> data) {
    _logs.add({
      'time': DateTime.now().toIso8601String(),
      'type': type,
      ...data,
    });
    if (_logs.length > 200) {
      _logs.removeRange(0, _logs.length - 200);
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    // Basic CORS for local tools.
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    req.response.headers.set('Access-Control-Allow-Headers', 'Content-Type, Authorization');

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;
    _addLog('request', {'method': req.method, 'path': path});

    try {
      if (path == '/health' || path == '/api/health') {
        await _json(req, 200, {
          'ok': true,
          'running': true,
          'model': modelName,
        });
        return;
      }

      // Web dashboard (handles its own auth / login page).
      if (req.method == 'GET' && (path == '/' || path == '/dashboard')) {
        await _serveDashboard(req);
        return;
      }
      if (req.method == 'POST' && path == '/api/login') {
        final body = await _readJsonBody(req);
        final key = (body['key'] ?? '').toString().trim();
        if (key.isNotEmpty && key == _apiKey) {
          req.response.headers.set('Set-Cookie',
              'ntoken=${Uri.encodeComponent(key)}; HttpOnly; SameSite=Lax; Path=/; Max-Age=2592000');
          await _json(req, 200, {'ok': true});
        } else {
          await _json(req, 401, {'ok': false, 'error': 'Invalid key'});
        }
        return;
      }
      if (req.method == 'POST' && path == '/api/logout') {
        req.response.headers.set(
            'Set-Cookie', 'ntoken=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0');
        await _json(req, 200, {'ok': true});
        return;
      }

      if (!_isAuthorized(req)) {
        await _json(req, 401, {
          'error': {
            'message': 'Invalid or missing API key.',
            'type': 'authentication_error',
          }
        });
        return;
      }

      if (req.method == 'GET' && (path == '/v1/models' || path == '/models')) {
        await _json(req, 200, {
          'object': 'list',
          'data': [
            {
              'id': modelName,
              'object': 'model',
              'owned_by': 'notrack-bridge-app',
            }
          ],
        });
        return;
      }

      if (req.method == 'POST' &&
          (path == '/v1/chat/completions' || path == '/chat/completions' || path == '/api/chat')) {
        await _handleChatCompletions(req);
        return;
      }

      if (req.method == 'POST' && path == '/api/send') {
        await _handleSimpleSend(req);
        return;
      }

      if (req.method == 'GET' && (path == '/api/debug' || path == '/debug')) {
        Map<String, dynamic> info = {};
        final provider = debugProvider;
        if (provider != null) {
          try {
            info = Map<String, dynamic>.from(await provider());
          } catch (e, st) {
            info = {
              'providerError': e.toString(),
              'providerStack': st.toString(),
            };
          }
        }
        await _json(req, 200, {
          'ok': true,
          'time': DateTime.now().toIso8601String(),
          'serverLogs': logs,
          ...info,
        });
        return;
      }

      if (req.method == 'POST' &&
          (path == '/api/debug/eval' || path == '/debug/eval')) {
        final body = await _readJsonBody(req);
        final script = (body['script'] ?? '').toString();
        final handler = evalHandler;
        if (script.trim().isEmpty || handler == null) {
          await _json(req, 400, {
            'ok': false,
            'error': 'script is required and the bridge must be initialized',
          });
          return;
        }
        try {
          final result =
              await handler(script).timeout(const Duration(seconds: 25));
          await _json(req, 200, {'ok': true, 'result': result});
        } catch (e) {
          await _json(req, 200, {'ok': false, 'error': e.toString()});
        }
        return;
      }

      // --- Web dashboard (authed) ---
      if (req.method == 'GET' && path == '/api/screenshot') {
        if (!_isAuthorized(req)) {
          await _json(req, 401, {'error': {'message': 'Unauthorized'}});
          return;
        }
        final provider = screenshotProvider;
        if (provider == null) {
          await _json(req, 503, {'error': {'message': 'Screenshot not available'}});
          return;
        }
        try {
          final bytes = await provider().timeout(const Duration(seconds: 20));
          req.response.statusCode = 200;
          req.response.headers.set('Content-Type', 'image/jpeg');
          req.response.headers.set('Cache-Control', 'no-store');
          req.response.add(bytes);
          await req.response.close();
        } catch (e) {
          await _json(req, 500, {'error': {'message': e.toString()}});
        }
        return;
      }
      if (req.method == 'POST' && path == '/api/input') {
        if (!_isAuthorized(req)) {
          await _json(req, 401, {'ok': false, 'error': 'Unauthorized'});
          return;
        }
        final handler = inputHandler;
        if (handler == null) {
          await _json(req, 503, {'ok': false, 'error': 'Input not available'});
          return;
        }
        try {
          final body = await _readJsonBody(req);
          await handler(body).timeout(const Duration(seconds: 15));
          await _json(req, 200, {'ok': true});
        } catch (e) {
          await _json(req, 200, {'ok': false, 'error': e.toString()});
        }
        return;
      }
      if (req.method == 'GET' && path == '/api/status') {
        if (!_isAuthorized(req)) {
          await _json(req, 401, {'error': {'message': 'Unauthorized'}});
          return;
        }
        Map<String, dynamic> info = {};
        final provider = debugProvider;
        if (provider != null) {
          try {
            info = Map<String, dynamic>.from(await provider());
          } catch (e) {
            info = {'error': e.toString()};
          }
        }
        await _json(req, 200, {
          'ok': true,
          'time': DateTime.now().toIso8601String(),
          'model': modelName,
          'serverLogs': logs,
          ...info,
        });
        return;
      }

      await _json(req, 404, {
        'error': {
          'message': 'Not found. Use POST /v1/chat/completions',
          'type': 'not_found',
        }
      });
    } catch (e, st) {
      _addLog('error', {'error': e.toString(), 'stack': st.toString()});
      await _json(req, 500, {
        'error': {
          'message': e.toString(),
          'type': 'server_error',
        }
      });
    }
  }

  bool _isAuthorized(HttpRequest req) {
    final auth = req.headers.value('authorization') ?? '';
    if (auth.toLowerCase().startsWith('bearer ')) {
      final token = auth.substring(7).trim();
      return token == _apiKey && _apiKey.isNotEmpty;
    }
    // Also allow x-api-key
    final x = req.headers.value('x-api-key') ?? '';
    if (x.isNotEmpty) return x == _apiKey;
    // Cookie session (web dashboard)
    final cookieHeader = req.headers.value('cookie') ?? '';
    for (final part in cookieHeader.split(';')) {
      final trimmed = part.trim();
      if (trimmed.startsWith('ntoken=')) {
        final token = Uri.decodeComponent(trimmed.substring('ntoken='.length));
        if (token == _apiKey && _apiKey.isNotEmpty) return true;
      }
    }
    return false;
  }

  Future<void> _handleChatCompletions(HttpRequest req) async {
    final body = await _readJsonBody(req);
    final messages = (body['messages'] as List? ?? []).whereType<Map>().toList();
    final tools = _extractTools(body['tools']);
    final prompt = _buildBridgePrompt(messages, tools);
    if (prompt.trim().isEmpty) {
      await _json(req, 400, {
        'error': {
          'message': 'No user message found in request.',
          'type': 'invalid_request_error'
        }
      });
      return;
    }

    final handler = _chatHandler;
    if (handler == null) {
      await _json(req, 503, {
        'error': {'message': 'Chat bridge is not ready.', 'type': 'service_unavailable'}
      });
      return;
    }

    final timeoutMs = (body['timeout_ms'] is num) ? (body['timeout_ms'] as num).toInt() : 180000;
    _addLog('chat_request', {
      'prompt_preview': _preview(prompt),
      'tools': tools.length,
      'messages': messages.length,
    });
    final reply = await handler(
      prompt,
      timeout: Duration(milliseconds: timeoutMs.clamp(5000, 300000)),
    );
    _addLog('chat_reply', {
      'reply_preview': _preview(reply),
      'reply_chars': reply.length,
    });

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = 'chatcmpl-${now}-${prompt.hashCode.abs()}';
    final stream = body['stream'] == true;
    final usage = {
      'prompt_tokens': prompt.length ~/ 4,
      'completion_tokens': reply.length ~/ 4,
      'total_tokens': (prompt.length + reply.length) ~/ 4,
    };

    // Translate the model's JSON tool-call response (if any) into an
    // OpenAI-compatible tool_calls response so OpenCode can execute tools
    // (shell/terminal, file edits, etc.) on the device.
    List<Map<String, dynamic>>? toolCalls;
    if (tools.isNotEmpty) {
      toolCalls = _parseToolCalls(reply, tools);
    }
    if (toolCalls != null && toolCalls.isNotEmpty) {
      _addLog('tool_calls', {
        'count': toolCalls.length,
        'names': toolCalls
            .map((c) => ((c['function'] as Map)['name'] ?? '').toString())
            .join(','),
      });
      if (stream) {
        await _writeSseToolCalls(req, id, now, toolCalls);
      } else {
        await _json(req, 200, {
          'id': id,
          'object': 'chat.completion',
          'created': now,
          'model': modelName,
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': null,
                'tool_calls': toolCalls,
              },
              'finish_reason': 'tool_calls',
            }
          ],
          'usage': usage,
        });
      }
      return;
    }

    final completion = {
      'id': id,
      'object': 'chat.completion',
      'created': now,
      'model': modelName,
      'choices': [
        {
          'index': 0,
          'message': {
            'role': 'assistant',
            'content': reply,
          },
          'finish_reason': 'stop',
        }
      ],
      'usage': usage,
    };

    if (stream) {
      await _writeSseCompletion(req, id, now, reply);
      return;
    }

    await _json(req, 200, completion);
  }

  Future<void> _writeSseToolCalls(
    HttpRequest req,
    String id,
    int created,
    List<Map<String, dynamic>> calls,
  ) async {
    req.response.statusCode = 200;
    req.response.headers.set('Content-Type', 'text/event-stream; charset=utf-8');
    req.response.headers.set('Cache-Control', 'no-cache');
    req.response.headers.set('Connection', 'keep-alive');

    Map<String, dynamic> chunk(Map<String, dynamic> delta, {String? finishReason}) => {
          'id': id,
          'object': 'chat.completion.chunk',
          'created': created,
          'model': modelName,
          'choices': [
            {
              'index': 0,
              'delta': delta,
              'finish_reason': finishReason,
            }
          ]
        };

    void writeChunk(Map<String, dynamic> data) {
      req.response.write('data: ${jsonEncode(data)}\n\n');
    }

    writeChunk(chunk({'role': 'assistant', 'content': ''}));
    for (var i = 0; i < calls.length; i++) {
      final call = calls[i];
      final fn = Map<String, dynamic>.from(call['function'] as Map);
      writeChunk(chunk({
        'tool_calls': [
          {
            'index': i,
            'id': call['id'],
            'type': 'function',
            'function': {
              'name': fn['name'],
              'arguments': fn['arguments'],
            },
          }
        ]
      }));
    }
    writeChunk(chunk({}, finishReason: 'tool_calls'));
    req.response.write('data: [DONE]\n\n');
    await req.response.close();
  }

  Future<void> _handleSimpleSend(HttpRequest req) async {
    final body = await _readJsonBody(req);
    final prompt = (body['message'] ?? body['prompt'] ?? '').toString();
    if (prompt.trim().isEmpty) {
      await _json(req, 400, {'ok': false, 'error': 'message is required'});
      return;
    }
    final handler = _chatHandler;
    if (handler == null) {
      await _json(req, 503, {'ok': false, 'error': 'bridge not ready'});
      return;
    }
    final reply = await handler(prompt, timeout: const Duration(seconds: 180));
    await _json(req, 200, {'ok': true, 'reply': reply});
  }

  Future<void> _writeSseCompletion(HttpRequest req, String id, int created, String reply) async {
    req.response.statusCode = 200;
    req.response.headers.set('Content-Type', 'text/event-stream; charset=utf-8');
    req.response.headers.set('Cache-Control', 'no-cache');
    req.response.headers.set('Connection', 'keep-alive');

    Map<String, dynamic> chunk(Map<String, dynamic> delta, {String? finishReason}) => {
          'id': id,
          'object': 'chat.completion.chunk',
          'created': created,
          'model': modelName,
          'choices': [
            {
              'index': 0,
              'delta': delta,
              'finish_reason': finishReason,
            }
          ]
        };

    void writeChunk(Map<String, dynamic> data) {
      req.response.write('data: ${jsonEncode(data)}\n\n');
    }

    writeChunk(chunk({'role': 'assistant', 'content': ''}));
    // Send as one chunk (bridge already waited for full reply).
    writeChunk(chunk({'content': reply}));
    writeChunk(chunk({}, finishReason: 'stop'));
    req.response.write('data: [DONE]\n\n');
    await req.response.close();
  }

  List<Map<String, dynamic>> _extractTools(dynamic raw) {
    if (raw is! List) return const [];
    final out = <Map<String, dynamic>>[];
    for (final item in raw.whereType<Map>()) {
      final type = (item['type'] ?? 'function').toString();
      if (type != 'function') continue;
      final fn = item['function'] is Map ? item['function'] as Map : item;
      final name = (fn['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      out.add({
        'name': name,
        'description': (fn['description'] ?? '').toString(),
        'parameters': fn['parameters'],
      });
    }
    return out;
  }

  /// notrack.ai free accounts accept at most 4,000 characters per message
  /// (Plus 12,000 / Pro 20,000) and silently ignore longer submits. Keep the
  /// OpenCode bridge prompt safely below that limit.
  static const int _maxBridgePromptChars = 3900;

  /// Strictly clips [s] to at most [max] UTF-16 code units, keeping the
  /// beginning and the end (where the actual question usually is).
  String _clip(String s, int max) {
    if (max <= 0) return '';
    if (s.length <= max) return s;
    if (max <= 12) return s.substring(0, max);
    const marker = '\n…\n';
    final keep = max - marker.length;
    final head = (keep * 3) ~/ 4;
    final tail = keep - head;
    return '${s.substring(0, head)}$marker${s.substring(s.length - tail)}';
  }

  /// Compact parameter summary from a JSON schema, e.g.
  /// `command*:string, timeout?:number, description?:string`.
  String _compactParams(dynamic schema) {
    if (schema is! Map) return '';
    final props = schema['properties'];
    if (props is! Map) {
      final t = schema['type'];
      return t is String ? t : '';
    }
    final req = <String>{};
    final r = schema['required'];
    if (r is List) req.addAll(r.map((e) => e.toString()));
    final parts = <String>[];
    for (final entry in props.entries) {
      final key = entry.key.toString();
      final p = entry.value;
      var typeName = 'any';
      if (p is Map) {
        final t = p['type'];
        if (t is String) {
          typeName = t;
        } else if (t is List) {
          typeName = t.map((e) => e.toString()).join('|');
        }
        final en = p['enum'];
        if (en is List && en.isNotEmpty) {
          typeName = en.take(5).map((e) => e.toString()).join('|');
        } else if (typeName == 'array' && p['items'] is Map) {
          final it = (p['items'] as Map)['type'];
          if (it is String) typeName = '$it[]';
        }
      }
      parts.add('$key${req.contains(key) ? '*' : '?'}:$typeName');
    }
    return _clip(parts.join(', '), 120);
  }

  String _buildToolLines(List<Map<String, dynamic>> tools) {
    final lines = <String>[];
    for (final t in tools) {
      final name = (t['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      final desc = _clip(
          (t['description'] ?? '')
              .toString()
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim(),
          55);
      final params = _compactParams(t['parameters']);
      var line = '- $name($params)${desc.isEmpty ? '' : ': $desc'}';
      line = _clip(line, 175);
      lines.add(line);
    }
    return lines.join('\n');
  }

  String _buildBridgePrompt(List<Map> messages, List<Map<String, dynamic>> tools) {
    var lastUser = -1;
    for (var i = messages.length - 1; i >= 0; i--) {
      if ((messages[i]['role'] ?? '').toString().toLowerCase() == 'user') {
        lastUser = i;
        break;
      }
    }
    final userText =
        lastUser >= 0 ? _messageContentToText(messages[lastUser]['content']).trim() : '';
    if (tools.isEmpty) {
      if (userText.isNotEmpty) return _clip(userText, _maxBridgePromptChars);
      if (messages.isNotEmpty) {
        return _clip(_messageContentToText(messages.last['content']).trim(),
            _maxBridgePromptChars);
      }
      return '';
    }

    final toolNamesById = <String, String>{};
    for (final m in messages) {
      final tcs = m['tool_calls'];
      if (tcs is List) {
        for (final tc in tcs.whereType<Map>()) {
          final id = (tc['id'] ?? '').toString();
          final fn = tc['function'];
          if (id.isNotEmpty && fn is Map) {
            toolNamesById[id] = (fn['name'] ?? '').toString();
          }
        }
      }
    }

    // Newest tool results matter most: keep [label, content] pairs.
    final toolResults = <List<String>>[];
    if (lastUser >= 0 && lastUser + 1 < messages.length) {
      for (final m in messages.sublist(lastUser + 1)) {
        if ((m['role'] ?? '').toString().toLowerCase() != 'tool') continue;
        final id = (m['tool_call_id'] ?? '').toString();
        final name = (m['name'] ?? toolNamesById[id] ?? 'tool').toString();
        final content = _messageContentToText(m['content']).trim();
        toolResults.add(['Tool `$name` returned:', _clip(content, 12000)]);
      }
    }

    const intro = '[NoTrack Bridge / OpenCode context]\n'
        "You are being used through OpenCode, an agentic coding assistant on the user's Android device. "
        'You cannot run commands directly. To use a tool, reply with ONLY a JSON object in this exact '
        'format (no markdown fences, no extra text): '
        '{"tool_calls":[{"name":"<tool_name>","arguments":{...}}]}. '
        'OpenCode runs the tools and sends you the results. If no tool is needed, reply normally as plain text.';
    const rules =
        'Rules: use the listed tools for shell/terminal/file/web tasks; only use names from the list; '
        'arguments must match the schema (required fields are marked *); multiple calls may be in the tool_calls array.';
    const instrTool =
        "[Instruction] Continue the user's task using the tool results above. If you need another tool, reply with ONLY the tool_calls JSON; otherwise give the final answer.";
    const instrPlain = "[Instruction] Respond to the user's message above.";

    final toolText = _buildToolLines(tools);
    var head = '$intro\nTools:\n$toolText\n$rules\n\n';
    final instr = toolResults.isEmpty ? instrPlain : instrTool;
    var reserve = instr.length + 4;
    if (head.length + reserve > _maxBridgePromptChars - 240) {
      // Too many huge tool schemas: clip the tool list section further.
      final over = head.length + reserve - (_maxBridgePromptChars - 240);
      final keep = toolText.length - over;
      final clippedTools = keep > 0 ? _clip(toolText, keep) : '';
      head = '$intro\nTools:\n$clippedTools\n$rules\n\n';
      reserve = instr.length + 4;
    }

    final sb = StringBuffer(head);
    var budget = _maxBridgePromptChars - head.length - reserve;

    String shownUser = '';
    if (userText.isNotEmpty) {
      const marker = '[User message]\n';
      final hasTools = toolResults.isNotEmpty;
      final separators = hasTools ? '\n\n[Tool results]\n'.length : 0;
      final avail = budget - marker.length - separators;
      if (avail > 40) {
        final want = hasTools ? (avail * 0.42).floor() : avail;
        shownUser = _clip(userText, want < avail ? want : avail);
      }
    }
    if (shownUser.isNotEmpty) {
      sb.write('[User message]\n');
      sb.write(shownUser);
      budget -= '[User message]\n'.length + shownUser.length;
    }
    if (toolResults.isNotEmpty) {
      const marker = '[Tool results]\n';
      final avail = budget - (shownUser.isNotEmpty ? 2 : 0) - marker.length;
      if (avail > 60) {
        if (shownUser.isNotEmpty) sb.write('\n\n');
        sb.write(marker);
        final picked = <String>[];
        var b = avail;
        for (var i = toolResults.length - 1; i >= 0; i--) {
          final label = toolResults[i][0];
          final content = toolResults[i][1];
          final sep = picked.isEmpty ? 0 : 2;
          final cap = b - sep - label.length - 1;
          if (cap < 60) break;
          final piece = '$label\n${_clip(content, cap)}';
          picked.add(piece);
          b -= piece.length + sep;
        }
        sb.write(picked.reversed.join('\n\n'));
      }
    }
    if (shownUser.isNotEmpty || toolResults.isNotEmpty) {
      sb.write('\n');
      sb.write(toolResults.isNotEmpty ? instrTool : instrPlain);
    }
    final out = sb.toString();
    return (out.length > _maxBridgePromptChars
            ? _clip(out, _maxBridgePromptChars)
            : out)
        .trim();
  }

  List<Map<String, dynamic>>? _parseToolCalls(
      String reply, List<Map<String, dynamic>> tools) {
    final valid = tools.map((t) => t['name'] as String).toSet();
    final values = _extractJsonValues(reply);
    for (final v in values) {
      final calls = _coerceToolCalls(v, valid);
      if (calls != null && calls.isNotEmpty) {
        final out = <Map<String, dynamic>>[];
        final stamp = DateTime.now().microsecondsSinceEpoch;
        for (var i = 0; i < calls.length; i++) {
          out.add({
            'id': 'call_${stamp}_$i',
            'type': 'function',
            'function': {
              'name': calls[i]['name'],
              'arguments': calls[i]['arguments'],
            },
          });
        }
        return out;
      }
    }
    return null;
  }

  List<Map<String, String>>? _coerceToolCalls(dynamic value, Set<String> valid) {
    final out = <Map<String, String>>[];
    dynamic list;
    if (value is Map) {
      if (value['tool_calls'] is List) {
        list = value['tool_calls'];
      } else if (value['tool_calls'] is Map) {
        list = [value['tool_calls']];
      } else if (value['tool_call'] != null) {
        list = [value['tool_call']];
      } else if (value['name'] is String || value['function'] is Map) {
        list = [value];
      }
    } else if (value is List) {
      list = value;
    }
    if (list is! List) return null;
    for (final item in list) {
      final call = _normalizeToolCall(item, valid);
      if (call != null) out.add(call);
    }
    return out.isEmpty ? null : out;
  }

  Map<String, String>? _normalizeToolCall(dynamic raw, Set<String> valid) {
    if (raw is! Map) return null;
    Map fn = raw;
    if (raw['function'] is Map) fn = raw['function'] as Map;
    final name = (fn['name'] ?? '').toString().trim();
    if (name.isEmpty || !valid.contains(name)) return null;
    dynamic args = fn['arguments'] ??
        fn['parameters'] ??
        fn['args'] ??
        fn['input'] ??
        raw['arguments'] ??
        raw['input'];
    if (args == null) args = <String, dynamic>{};
    String argsJson;
    if (args is String) {
      final t = args.trim();
      if (t.isEmpty) {
        argsJson = '{}';
      } else {
        try {
          argsJson = jsonEncode(jsonDecode(t));
        } catch (_) {
          if (name == 'bash' || name.contains('shell') || name.contains('command')) {
            argsJson = jsonEncode({'command': t});
          } else {
            argsJson = jsonEncode({'input': t});
          }
        }
      }
    } else {
      argsJson = jsonEncode(args);
    }
    return {'name': name, 'arguments': argsJson};
  }

  List<dynamic> _extractJsonValues(String text) {
    final out = <dynamic>[];
    var i = 0;
    while (i < text.length) {
      final ch = text[i];
      if (ch != '{' && ch != '[') {
        i++;
        continue;
      }
      final end = _findMatchingBracket(text, i);
      if (end == -1) {
        i++;
        continue;
      }
      final candidate = text.substring(i, end + 1);
      try {
        out.add(jsonDecode(candidate));
        i = end + 1;
      } catch (_) {
        i++;
      }
    }
    return out;
  }

  int _findMatchingBracket(String s, int start) {
    final stack = <String>[];
    var inString = false;
    var escaped = false;
    for (var i = start; i < s.length; i++) {
      final c = s[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == '\\') {
          escaped = true;
        } else if (c == '"') {
          inString = false;
        }
        continue;
      }
      if (c == '"') {
        inString = true;
      } else if (c == '{') {
        stack.add('}');
      } else if (c == '[') {
        stack.add(']');
      } else if (c == '}' || c == ']') {
        if (stack.isEmpty || stack.last != c) return -1;
        stack.removeLast();
        if (stack.isEmpty) return i;
      }
    }
    return -1;
  }

  String _messageContentToText(dynamic content) {
    if (content == null) return '';
    if (content is String) return content;
    if (content is List) {
      final parts = <String>[];
      for (final item in content) {
        if (item is Map) {
          if (item['type'] == 'text' && item['text'] != null) {
            parts.add(item['text'].toString());
          } else if (item['text'] != null) {
            parts.add(item['text'].toString());
          }
        } else if (item is String) {
          parts.add(item);
        }
      }
      return parts.join('\n');
    }
    return content.toString();
  }

  Future<Map<String, dynamic>> _readJsonBody(HttpRequest req) async {
    final raw = await utf8.decoder.bind(req).join();
    if (raw.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return <String, dynamic>{'value': decoded};
  }

  Future<void> _json(HttpRequest req, int status, Map<String, dynamic> data) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(data));
    await req.response.close();
  }

  String _preview(String s) {
    final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.length <= 120) return t;
    return '${t.substring(0, 120)}...';
  }

  Future<void> _serveDashboard(HttpRequest req) async {
    final authed = _isAuthorized(req);
    req.response.statusCode = 200;
    req.response.headers.set('Content-Type', 'text/html; charset=utf-8');
    req.response.headers.set('Cache-Control', 'no-store');
    req.response.write(_dashboardHtml(authed: authed, title: dashboardTitle));
    await req.response.close();
  }

  String _dashboardHtml({required bool authed, required String title}) {
    final safeTitle = const HtmlEscape().convert(title);
    return '''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>$safeTitle</title>
<style>
  :root{--bg:#0b1220;--card:#121b2e;--muted:#93a4c7;--text:#e8eefc;--accent:#4f8cff;--ok:#2ecc71;--bad:#ff6b6b;--line:#22304f}
  *{box-sizing:border-box} body{margin:0;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;background:var(--bg);color:var(--text)}
  header{padding:14px 16px;border-bottom:1px solid var(--line);display:flex;gap:10px;align-items:center;justify-content:space-between;position:sticky;top:0;background:rgba(11,18,32,.92);backdrop-filter:blur(6px)}
  h1{font-size:16px;margin:0} .muted{color:var(--muted);font-size:12px}
  main{padding:14px;display:grid;gap:14px;grid-template-columns:1fr} @media(min-width:1000px){main{grid-template-columns:1.1fr .9fr}}
  .card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px}
  .card h2{margin:0 0 10px 0;font-size:14px}
  .row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
  input,button,textarea{font:inherit} input,textarea{background:#0c1526;color:var(--text);border:1px solid #314467;border-radius:8px;padding:9px 10px}
  input{min-width:0} button{background:#1a2742;color:var(--text);border:1px solid #35507e;border-radius:8px;padding:9px 12px;cursor:pointer}
  button.primary{background:var(--accent);border-color:var(--accent);color:white} button:disabled{opacity:.5;cursor:default}
  #shotWrap{background:#060b14;border:1px solid var(--line);border-radius:10px;min-height:260px;display:flex;align-items:center;justify-content:center;overflow:hidden;position:relative}
  #shot{max-width:100%;width:100%;height:auto;display:block;cursor:crosshair}
  #status{white-space:pre-wrap;font-size:12px;line-height:1.45;color:#d7e3ff;max-height:280px;overflow:auto}
  #logs{white-space:pre-wrap;font-size:11px;line-height:1.4;color:#c8d6f2;max-height:260px;overflow:auto}
  .pill{display:inline-block;padding:3px 8px;border-radius:999px;font-size:11px;border:1px solid var(--line);background:#0c1526}
  .ok{color:var(--ok)} .bad{color:var(--bad)}
  .grid2{display:grid;grid-template-columns:1fr 1fr;gap:8px}
  .field{display:flex;flex-direction:column;gap:4px} label{font-size:12px;color:var(--muted)}
  .small{font-size:12px;color:var(--muted)}
  #loginBox{max-width:420px;margin:40px auto;padding:18px}
</style>
</head>
<body>
<header>
  <div><h1>$safeTitle</h1><div class="muted">Local web dashboard (no Android app needed)</div></div>
  <div class="row"><span id="authState" class="pill">${authed ? 'logged in' : 'locked'}</span><button id="logoutBtn" ${authed ? '' : 'style="display:none"'}>Logout</button></div>
</header>

<div id="loginBox" class="card" style="${authed ? 'display:none' : ''}">
  <h2>Login</h2>
  <div class="small" style="margin-bottom:10px">Enter the bridge API key to open the dashboard.</div>
  <div class="row">
    <input id="keyInput" type="password" placeholder="API key (nb_...)" style="flex:1"/>
    <button class="primary" id="loginBtn">Login</button>
  </div>
  <div id="loginErr" class="small bad" style="margin-top:8px"></div>
</div>

<main id="app" style="${authed ? '' : 'display:none'}">
  <section class="card">
    <h2>Browser (remote view) — login / use notrack.ai here</h2>
    <div class="small" style="margin-bottom:8px">Tap the screenshot to click. Use the text box to type. This controls the real headless browser session.</div>
    <div id="shotWrap"><img id="shot" alt="Browser screenshot"/></div>
    <div class="row" style="margin-top:10px">
      <input id="typeInput" placeholder="Type text into focused field..." style="flex:1"/>
      <button id="typeBtn">Type</button>
      <button id="enterBtn">Enter</button>
      <button id="backBtn">Backspace</button>
    </div>
    <div class="row" style="margin-top:8px">
      <button id="upBtn">Scroll Up</button>
      <button id="downBtn">Scroll Down</button>
      <span class="small">মোবাইল: স্ক্রিনশটে ট্যাপ = ক্লিক/টাচ। স্ক্রল বাটন ব্যবহার করুন।</span>
    </div>
    <div class="row" style="margin-top:8px">
      <input id="navInput" placeholder="https://notrack.ai/chat" style="flex:1"/>
      <button id="navBtn">Go</button>
      <button id="reloadBtn">Reload bridge</button>
      <button id="refreshShotBtn">Refresh view</button>
    </div>
    <div class="small" id="shotInfo" style="margin-top:6px"></div>
  </section>

  <section class="card">
    <h2>Status</h2>
    <div class="row" style="margin-bottom:8px">
      <span id="pillRunning" class="pill">running: ?</span>
      <span id="pillReady" class="pill">ready: ?</span>
      <span id="pillLoggedIn" class="pill">logged in: ?</span>
      <span id="pillBusy" class="pill">busy: ?</span>
    </div>
    <div id="status">Loading...</div>
    <h2 style="margin-top:12px">Recent server logs</h2>
    <div id="logs"></div>
  </section>
</main>

<script>
const authed = ${authed ? 'true' : 'false'};
const q = (id)=>document.getElementById(id);
async function api(path, opts={}){
  const r = await fetch(path, {headers:{'Content-Type':'application/json', ...(opts.headers||{})}, credentials:'same-origin', ...opts});
  const ct = r.headers.get('content-type')||'';
  if(ct.includes('application/json')) return {ok:r.ok, status:r.status, data: await r.json()};
  return {ok:r.ok, status:r.status, data: await r.text()};
}
function esc(s){return (s??'').toString().replace(/[&<>"']/g, c=>({ '&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;' }[c]));}

if(q('loginBtn')) q('loginBtn').onclick = async ()=>{
  q('loginErr').textContent='';
  const key = q('keyInput').value.trim();
  const res = await api('/api/login',{method:'POST', body: JSON.stringify({key})});
  if(res.ok && res.data && res.data.ok){ location.reload(); }
  else { q('loginErr').textContent = (res.data && res.data.error) || 'Login failed'; }
};
if(q('logoutBtn')) q('logoutBtn').onclick = async ()=>{ await api('/api/logout',{method:'POST', body:'{}'}); location.reload(); };

async function loadStatus(){
  if(!${authed ? 'true' : 'false'}) return;
  try{
    const res = await api('/api/status');
    if(res.status===401){ location.reload(); return; }
    const d = res.data || {};
    const p = d.page || {};
    q('pillRunning').textContent = 'running: ' + !!d.running;
    q('pillReady').textContent = 'ready: ' + !!d.ready;
    q('pillLoggedIn').textContent = 'site logged in: ' + !!d.loggedIn;
    q('pillBusy').textContent = 'busy: ' + !!p.busy;
    q('pillLoggedIn').className = 'pill ' + (d.loggedIn ? 'ok':'bad');
    const snap = d.lastSnapshot || {};
    const lines = [
      'time: ' + (d.time||''),
      'url: ' + (p.url||snap.url||''),
      'title: ' + (p.title||snap.title||''),
      'messages: ' + (p.messages ? p.messages.length : (snap.messageCount ?? '?')),
      'lastError: ' + (d.lastError||''),
      'cdpConnected: ' + d.cdpConnected + '  chromiumRunning: ' + d.chromiumRunning,
    ];
    const msgs = (p.messages||[]).slice(-6);
    if(msgs.length){
      lines.push('', 'Last messages:');
      for(const m of msgs){ lines.push('- ['+m.role+'] ' + (m.text||'').slice(0,220)); }
    }
    q('status').textContent = lines.join('\\n');
    const logs = (d.serverLogs||[]).slice(-20);
    q('logs').textContent = logs.map(l=>JSON.stringify(l)).join('\\n');
  }catch(e){ q('status').textContent = 'Status error: ' + e; }
}

let shotBusy=false;
async function refreshShot(){
  if(!${authed ? 'true' : 'false'} || shotBusy) return;
  shotBusy=true;
  try{
    const r = await fetch('/api/screenshot?ts='+Date.now(), {credentials:'same-origin'});
    if(r.status===401){ location.reload(); return; }
    if(!r.ok){ q('shotInfo').textContent = 'Screenshot error: ' + r.status; return; }
    const blob = await r.blob();
    const url = URL.createObjectURL(blob);
    const img = q('shot');
    const old = img.dataset.url;
    img.src = url; img.dataset.url = url;
    if(old) URL.revokeObjectURL(old);
    q('shotInfo').textContent = 'Screenshot updated ' + new Date().toLocaleTimeString();
  }catch(e){ q('shotInfo').textContent = 'Screenshot error: ' + e; }
  finally{ shotBusy=false; }
}

if(q('shot')){
  const img=q('shot');
  img.addEventListener('dragstart', e=>e.preventDefault());
  let touchStartY=null, touchStartX=null, touchMoved=false;
  img.addEventListener('touchstart', (ev)=>{ if(ev.touches.length!==1) return; touchStartY=ev.touches[0].clientY; touchStartX=ev.touches[0].clientX; touchMoved=false; }, {passive:true});
  img.addEventListener('touchmove', (ev)=>{ if(touchStartY==null||ev.touches.length!==1) return; const dy=touchStartY-ev.touches[0].clientY; const dx=touchStartX-ev.touches[0].clientX; if(Math.abs(dy)>10||Math.abs(dx)>10) touchMoved=true; }, {passive:true});
  img.addEventListener('touchend', async (ev)=>{
    if(touchStartY==null) return;
    const t = ev.changedTouches[0];
    const rect = img.getBoundingClientRect();
    const x = (t.clientX - rect.left) * (img.naturalWidth / rect.width);
    const y = (t.clientY - rect.top) * (img.naturalHeight / rect.height);
    const dy = touchStartY - t.clientY;
    touchStartY=null; touchStartX=null;
    if(touchMoved && Math.abs(dy)>25){
      await api('/api/input',{method:'POST', body: JSON.stringify({action:'scroll', x, y, deltaY: dy*2})});
      setTimeout(refreshShot, 450);
      return;
    }
    await api('/api/input',{method:'POST', body: JSON.stringify({action:'click', x, y})});
    setTimeout(refreshShot, 600);
  }, {passive:true});
  img.onclick = async (ev)=>{
    if(!img.naturalWidth) return;
    const rect = img.getBoundingClientRect();
    const x = (ev.clientX - rect.left) * (img.naturalWidth / rect.width);
    const y = (ev.clientY - rect.top) * (img.naturalHeight / rect.height);
    await api('/api/input',{method:'POST', body: JSON.stringify({action:'click', x, y})});
    setTimeout(refreshShot, 600);
  };
}
if(q('typeBtn')) q('typeBtn').onclick = async ()=>{
  const text=q('typeInput').value; if(!text) return;
  await api('/api/input',{method:'POST', body: JSON.stringify({action:'type', text})});
  q('typeInput').value='';
  setTimeout(refreshShot, 500);
};
if(q('enterBtn')) q('enterBtn').onclick = async ()=>{ await api('/api/input',{method:'POST', body: JSON.stringify({action:'key', key:'Enter'})}); setTimeout(refreshShot, 700); };
if(q('backBtn')) q('backBtn').onclick = async ()=>{ await api('/api/input',{method:'POST', body: JSON.stringify({action:'key', key:'Backspace'})}); setTimeout(refreshShot, 400); };
if(q('upBtn')) q('upBtn').onclick = async ()=>{ await api('/api/input',{method:'POST', body: JSON.stringify({action:'scroll', deltaY:-500})}); setTimeout(refreshShot, 400); };
if(q('downBtn')) q('downBtn').onclick = async ()=>{ await api('/api/input',{method:'POST', body: JSON.stringify({action:'scroll', deltaY:500})}); setTimeout(refreshShot, 400); };
if(q('navBtn')) q('navBtn').onclick = async ()=>{
  const url=q('navInput').value.trim(); if(!url) return;
  q('shotInfo').textContent='Navigating...';
  await api('/api/input',{method:'POST', body: JSON.stringify({action:'navigate', url})});
  setTimeout(()=>{ refreshShot(); loadStatus(); }, 2500);
};
if(q('reloadBtn')) q('reloadBtn').onclick = async ()=>{
  q('shotInfo').textContent='Reloading bridge...';
  await api('/api/input',{method:'POST', body: JSON.stringify({action:'reload'})});
  setTimeout(()=>{ refreshShot(); loadStatus(); }, 2500);
};
if(q('refreshShotBtn')) q('refreshShotBtn').onclick = refreshShot;

if(${authed ? 'true' : 'false'}){
  loadStatus(); refreshShot();
  setInterval(loadStatus, 5000);
  setInterval(refreshShot, 4000);
}
</script>
</body>
</html>''';
  }
}
