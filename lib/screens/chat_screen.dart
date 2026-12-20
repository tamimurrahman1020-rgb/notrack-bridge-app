import 'package:flutter/material.dart';

class ChatMessage {
  final String role; // user | assistant | unknown
  final String text;
  final bool localOnly;

  const ChatMessage({
    required this.role,
    required this.text,
    this.localOnly = false,
  });
}

class ChatScreen extends StatefulWidget {
  final List<ChatMessage> messages;
  final Future<void> Function(String text) onSend;
  final VoidCallback onOpenWebsite;
  final Future<void> Function() onRefresh;
  final String lastBridgeRaw;

  const ChatScreen({
    super.key,
    required this.messages,
    required this.onSend,
    required this.onOpenWebsite,
    required this.onRefresh,
    required this.lastBridgeRaw,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  bool _sending = false;
  bool _showDebug = false;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _handleSend() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    _input.clear();
    try {
      await widget.onSend(text);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent + 120,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final messages = widget.messages;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'App chat interface (bridged to notrack.ai)',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              TextButton.icon(
                onPressed: widget.onOpenWebsite,
                icon: const Icon(Icons.web, size: 18),
                label: const Text('Website'),
              ),
            ],
          ),
        ),
        if (_showDebug)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              widget.lastBridgeRaw.isEmpty
                  ? 'No bridge data yet.'
                  : 'Last bridge payload:\n${widget.lastBridgeRaw}',
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 8,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        Expanded(
          child: messages.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      'No messages detected yet.\n\n1) Open Website and login.\n2) Make sure the chat page is open.\n3) Send a message from here.\n\nIf replies do not appear, use "Website" view and check the page selectors.',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.all(12),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final m = messages[index];
                    final isUser = m.role == 'user';
                    final isAi = m.role == 'assistant';
                    final align = isUser
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start;
                    final bubbleColor = isUser
                        ? Theme.of(context).colorScheme.primaryContainer
                        : isAi
                            ? Theme.of(context).colorScheme.secondaryContainer
                            : Theme.of(context).colorScheme.surfaceContainerHighest;
                    final label = isUser
                        ? 'You'
                        : isAi
                            ? 'AI'
                            : 'Message';
                    return Column(
                      crossAxisAlignment: align,
                      children: [
                        Container(
                          constraints: const BoxConstraints(maxWidth: 700),
                          margin: const EdgeInsets.symmetric(vertical: 4),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: bubbleColor,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                label,
                                style: Theme.of(context)
                                    .textTheme
                                    .labelSmall
                                    ?.copyWith(fontWeight: FontWeight.bold),
                              ),
                              const SizedBox(height: 4),
                              SelectableText(m.text),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Debug',
                  onPressed: () => setState(() => _showDebug = !_showDebug),
                  icon: Icon(_showDebug ? Icons.bug_report : Icons.bug_report_outlined),
                ),
                IconButton(
                  tooltip: 'Refresh bridge',
                  onPressed: () async {
                    await widget.onRefresh();
                  },
                  icon: const Icon(Icons.sync),
                ),
                Expanded(
                  child: TextField(
                    controller: _input,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _handleSend(),
                    decoration: const InputDecoration(
                      hintText: 'Type message...',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _sending ? null : _handleSend,
                  child: _sending
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
