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
    return false;
  }

  Future<void> _handleChatCompletions(HttpRequest req) async {
    final body = await _readJsonBody(req);
    final messages = (body['messages'] as List? ?? []).whereType<Map>().toList();
    final prompt = _extractPrompt(messages);
    if (prompt.trim().isEmpty) {
      await _json(req, 400, {
        'error': {'message': 'No user message found in request.', 'type': 'invalid_request_error'}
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
    _addLog('chat_request', {'prompt_preview': _preview(prompt)});
    final reply = await handler(prompt, timeout: Duration(milliseconds: timeoutMs.clamp(5000, 300000)));
    _addLog('chat_reply', {'reply_preview': _preview(reply)});

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = 'chatcmpl-${now}-${prompt.hashCode.abs()}';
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
      'usage': {
        'prompt_tokens': prompt.length ~/ 4,
        'completion_tokens': reply.length ~/ 4,
        'total_tokens': (prompt.length + reply.length) ~/ 4,
      },
    };

    // If client asked for stream (not fully supported), return non-stream JSON.
    // Some clients require SSE; handle simple case.
    final stream = body['stream'] == true;
    if (stream) {
      await _writeSseCompletion(req, id, now, reply);
      return;
    }

    await _json(req, 200, completion);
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

  String _extractPrompt(List<Map> messages) {
    // Prefer the last user message.
    for (var i = messages.length - 1; i >= 0; i--) {
      final m = messages[i];
      final role = (m['role'] ?? '').toString().toLowerCase();
      if (role == 'user') {
        return _messageContentToText(m['content']);
      }
    }
    // Fallback: last message content.
    if (messages.isNotEmpty) {
      return _messageContentToText(messages.last['content']);
    }
    return '';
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
}
