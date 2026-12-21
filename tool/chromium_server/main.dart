import 'dart:async';
import 'dart:io';

import '../../lib/services/bridge_service.dart';
import '../../lib/services/local_api_server.dart';
import 'chromium_bridge.dart';

/// Standalone bridge server: drives notrack.ai in headless Chromium and
/// exposes the same OpenAI-compatible local API that the Flutter app used to
/// provide on port 8787. No Android app is needed.
///
/// Run:  /root/flutter-sdk/bin/dart tool/chromium_server/main.dart
///
/// Environment overrides:
///   NOTRACK_BRIDGE_PORT      (default 8787)
///   NOTRACK_BRIDGE_KEY       (default: the key configured in OpenCode)
///   NOTRACK_CDP_PORT         (default 9333)
///   NOTRACK_CHROMIUM_PROFILE (default /tmp/opencode/notrack-chromium-profile)
///   NOTRACK_CHROMIUM        (default: auto-detected chromium binary)
///   NOTRACK_URL             (default https://notrack.ai/chat)
const String defaultApiKey = 'nb_opW5A2OejpqHP3CNTjRA2q7gMYbUGjVJnrVjZXiS';

const String defaultUserAgent =
    'Mozilla/5.0 (Linux; Android 16; RMX3939 Build/BP2A.250605.031.A3; wv) '
    'AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 '
    'Chrome/141.0.0.0 Mobile Safari/537.36';

String _findChromium() {
  for (final path in const [
    '/usr/lib/chromium/chromium',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
  ]) {
    if (File(path).existsSync()) return path;
  }
  return 'chromium';
}

void _log(String message) {
  // ignore: avoid_print
  print('${DateTime.now().toIso8601String()} $message');
}

Future<void> main(List<String> args) async {
  final env = Platform.environment;
  final port = int.tryParse(env['NOTRACK_BRIDGE_PORT'] ?? '') ?? 8787;
  final apiKey = (env['NOTRACK_BRIDGE_KEY'] ?? '').isNotEmpty
      ? env['NOTRACK_BRIDGE_KEY']!
      : defaultApiKey;
  final debugPort = int.tryParse(env['NOTRACK_CDP_PORT'] ?? '') ?? 9333;
  final userDataDir = env['NOTRACK_CHROMIUM_PROFILE'] ??
      '/tmp/opencode/notrack-chromium-profile';
  final chromium = env['NOTRACK_CHROMIUM'] ?? _findChromium();
  final url = env['NOTRACK_URL'] ?? 'https://notrack.ai/chat';
  final userAgent = env['NOTRACK_USER_AGENT'] ?? defaultUserAgent;

  _log('starting bridge server (pid=$pid, chromium=$chromium)');
  final bridge = ChromiumBridge(
    chromiumPath: chromium,
    debugPort: debugPort,
    userDataDir: userDataDir,
    url: url,
    userAgent: userAgent,
  );
  await bridge.start();

  final server = LocalApiServer();
  server.dashboardTitle = 'NoTrack Bridge Server';
  server.debugProvider = bridge.debugInfo;
  server.evalHandler = bridge.evalRaw;
  server.screenshotProvider = bridge.screenshot;
  server.inputHandler = (action) async {
    final type = (action['action'] ?? '').toString();
    switch (type) {
      case 'click':
        final x = (action['x'] as num).toDouble();
        final y = (action['y'] as num).toDouble();
        await bridge.click(x, y);
      case 'type':
        final text = (action['text'] ?? '').toString();
        if (text.isNotEmpty) await bridge.typeText(text);
      case 'key':
        final key = (action['key'] ?? '').toString();
        final mods = (action['modifiers'] as List? ?? const [])
            .map((e) => e.toString())
            .toList();
        if (key.isNotEmpty) await bridge.pressKey(key, modifiers: mods);
      case 'scroll':
        final x = (action['x'] as num?)?.toDouble() ?? 200;
        final y = (action['y'] as num?)?.toDouble() ?? 400;
        final dy = (action['deltaY'] as num?)?.toDouble() ?? 300;
        await bridge.scroll(x, y, dy);
      case 'navigate':
        final target = (action['url'] ?? '').toString().trim();
        if (target.isNotEmpty) {
          await bridge.navigate(target);
          // Give the page time to load, then install the bridge script so the
          // generic chat bridge works on other sites too.
          await Future<void>.delayed(const Duration(seconds: 4));
          try {
            await bridge.evalRaw(BridgeScripts.installObserver(headless: true));
          } catch (_) {}
        }
      case 'reload':
        await bridge.reload();
      default:
        throw ArgumentError('Unknown input action: $type');
    }
  };
  await server.start(
    port: port,
    apiKey: apiKey,
    chatHandler: bridge.sendAndWait,
  );
  _log('local API server listening on http://127.0.0.1:$port/v1');
  _log('model: ${server.modelName}, api key: ${apiKey.substring(0, 7)}...');

  final done = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) {
    if (!done.isCompleted) done.complete();
  });
  ProcessSignal.sigterm.watch().listen((_) {
    if (!done.isCompleted) done.complete();
  });
  // Keep the isolate alive even if the HTTP server socket is closed by an
  // external error; the server restarts on the next request.
  Timer.periodic(const Duration(seconds: 30), (_) {});

  await done.future;
  _log('shutting down');
  await server.stop();
  await bridge.stop();
  exit(0);
}
