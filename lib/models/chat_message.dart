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
