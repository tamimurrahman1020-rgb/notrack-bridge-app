import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class ServerScreen extends StatefulWidget {
  final bool serverRunning;
  final String serverStatus;
  final String apiKey;
  final int port;
  final String localIp;
  final List<Map<String, dynamic>> logs;
  final String backgroundStatus;
  final Future<void> Function(bool value) onToggleServer;
  final Future<String> Function() onRegenerateKey;
  final Future<void> Function(int port) onPortChanged;
  final Future<void> Function() onRefresh;
  final Future<void> Function(String key) onSetApiKey;
  final Future<String> Function() onReconnectBackground;

  const ServerScreen({
    super.key,
    required this.serverRunning,
    required this.serverStatus,
    required this.apiKey,
    required this.port,
    required this.localIp,
    required this.logs,
    required this.onToggleServer,
    required this.onRegenerateKey,
    required this.onPortChanged,
    required this.onRefresh,
    required this.onSetApiKey,
    required this.backgroundStatus,
    required this.onReconnectBackground,
  });

  @override
  State<ServerScreen> createState() => _ServerScreenState();
}

class _ServerScreenState extends State<ServerScreen> {
  late bool _running;
  late String _apiKey;
  late int _port;
  late TextEditingController _portController;
  late String _bgStatus;
  bool _showKey = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _running = widget.serverRunning;
    _apiKey = widget.apiKey;
    _port = widget.port;
    _bgStatus = widget.backgroundStatus;
    _portController = TextEditingController(text: _port.toString());
  }

  @override
  void dispose() {
    _portController.dispose();
    super.dispose();
  }

  String get _baseUrl => 'http://${widget.localIp}:$_port';
  String get _chatUrl => '$_baseUrl/v1/chat/completions';

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$label copied')));
  }

  Future<void> _toggle(bool v) async {
    setState(() => _busy = true);
    try {
      await widget.onToggleServer(v);
      if (!mounted) return;
      setState(() => _running = v);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _regen() async {
    setState(() => _busy = true);
    try {
      final newKey = await widget.onRegenerateKey();
      if (!mounted) return;
      setState(() => _apiKey = newKey);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('API key regenerated.')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setKeyManual() async {
    final ctrl = TextEditingController(text: _apiKey);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set API key'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(labelText: 'API key'),
          autofocus: true,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (v == null || v.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.onSetApiKey(v);
      if (!mounted) return;
      setState(() => _apiKey = v);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('API key saved')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _savePort() async {
    final v = int.tryParse(_portController.text.trim());
    if (v == null || v < 1 || v > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Invalid port')));
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.onPortChanged(v);
      if (!mounted) return;
      setState(() => _port = v);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Port saved')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reconnectBackground() async {
    setState(() => _busy = true);
    try {
      final status = await widget.onReconnectBackground();
      if (!mounted) return;
      setState(() => _bgStatus = status);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(status)),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final logs = widget.logs.reversed.take(50).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Local API Server'),
        actions: [
          IconButton(
            onPressed: _busy ? null : () async { await widget.onRefresh(); if (mounted) setState(() {}); },
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Server',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      Switch(
                        value: _running,
                        onChanged: _busy ? null : _toggle,
                      ),
                    ],
                  ),
                  Text(_running ? 'Running' : 'Stopped'),
                  const SizedBox(height: 8),
                  Text('Status: ${widget.serverStatus}', style: Theme.of(context).textTheme.bodySmall),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _portController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Port',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      FilledButton.tonal(
                        onPressed: _busy ? null : _savePort,
                        child: const Text('Save port'),
                      ),
                      const SizedBox(width: 12),
                      Text('Local IP: ${widget.localIp}'),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Background bridge', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text(_bgStatus),
                  const SizedBox(height: 6),
                  const Text(
                    'An invisible WebView keeps the notrack.ai chat open while you use OpenCode. '
                    'The foreground service keeps the process alive when the app is minimized; '
                    'if the session expires or the page was closed, reconnect here.',
                  ),
                  const SizedBox(height: 10),
                  FilledButton.tonalIcon(
                    onPressed: _busy ? null : _reconnectBackground,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Reconnect background bridge'),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('API Key', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  SelectableText(_showKey ? _apiKey : '•' * (_apiKey.length.clamp(8, 24))),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: () => setState(() => _showKey = !_showKey),
                        child: Text(_showKey ? 'Hide' : 'Show'),
                      ),
                      OutlinedButton(
                        onPressed: () => _copy(_apiKey, 'API key'),
                        child: const Text('Copy key'),
                      ),
                      OutlinedButton(
                        onPressed: _busy ? null : _regen,
                        child: const Text('Regenerate'),
                      ),
                      OutlinedButton(
                        onPressed: _busy ? null : _setKeyManual,
                        child: const Text('Set key'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('OpenCode / API endpoint', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  SelectableText(_chatUrl),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: () => _copy(_chatUrl, 'Endpoint URL'),
                        child: const Text('Copy endpoint'),
                      ),
                      OutlinedButton(
                        onPressed: () => _copy(_baseUrl, 'Base URL'),
                        child: const Text('Copy base URL'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('Use this as an OpenAI-compatible endpoint:'),
                  const SizedBox(height: 6),
                  SelectableText(
                    'Base URL: $_baseUrl/v1\n'
                    'Chat completions: $_chatUrl\n'
                    'Local (same device): http://127.0.0.1:$_port/v1/chat/completions\n'
                    'Model: notrack-web-bridge\n'
                    'Auth: Bearer <your API key>',
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'OpenCode setup (example):\n'
                    '• Provider type: OpenAI-compatible / custom endpoint\n'
                    '• Base URL: <base URL above>\n'
                    '• API key: <key above>\n'
                    '• Model: notrack-web-bridge\n\n'
                    'Then send a message from OpenCode. The app will forward it to the website chat and return the AI reply.',
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Recent logs', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  if (logs.isEmpty)
                    const Text('No logs yet.')
                  else
                    for (final log in logs)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text(
                          '${log['time'] ?? ''}  ${log['type'] ?? ''}  ${log['path'] ?? ''} ${log['prompt_preview'] ?? log['reply_preview'] ?? log['error'] ?? ''}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
