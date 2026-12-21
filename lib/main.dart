import 'dart:async';
import 'dart:ui' show FlutterView;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'screens/login_screen.dart';
import 'services/bridge_runtime.dart';

const MethodChannel _appChannel = MethodChannel('notrack_bridge/app');

void main() {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  // Start the API server + background WebView bridge immediately, even when
  // the Android foreground service started this Flutter engine in the
  // background without any UI/view attached.
  unawaited(BridgeRuntime.instance.bootstrap());
  _UiHost(binding);
}

/// Attaches the Flutter UI to whichever platform view the activity provides.
///
/// The engine is owned by the Android foreground service (BackgroundEngine)
/// and outlives the activity, so the widget tree may need to be (re)attached
/// when an activity is opened, closed or recreated. While no activity exists
/// the app runs headless: only the API server and the background bridge are
/// active.
class _UiHost {
  _UiHost(this.binding) {
    _appChannel.setMethodCallHandler(_onPlatformCall);
    Timer.periodic(const Duration(seconds: 1), (_) => _tryAttach());
    _tryAttach();
  }

  final WidgetsBinding binding;

  FlutterView? _attachedView;
  bool _mounted = false;
  bool _activityPresent = true;
  bool _forceFresh = false;

  Future<dynamic> _onPlatformCall(MethodCall call) async {
    switch (call.method) {
      case 'uiAttached':
        _activityPresent = true;
        // If a previous widget tree is still mounted it was attached to the
        // view of a destroyed activity: rebuild it against the new view.
        _forceFresh = _mounted;
        _tryAttach();
      case 'uiDetached':
        _activityPresent = false;
        _mounted = false;
        _forceFresh = true;
    }
    return null;
  }

  void _tryAttach() {
    if (!_activityPresent) return;
    // The engine keeps the previous activity's view registered after it is
    // destroyed, so pick the newest view instead of relying on `implicitView`.
    final views = binding.platformDispatcher.views.toList();
    if (views.isEmpty) return;
    final view = views.last;
    if (_mounted && !_forceFresh && identical(view, _attachedView)) return;
    _attachedView = view;
    _mounted = true;
    _forceFresh = false;
    runWidget(View(view: view, child: const NotrackBridgeApp()));
  }
}

class NotrackBridgeApp extends StatelessWidget {
  const NotrackBridgeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'NoTrack Bridge',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0F766E),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF14B8A6),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const LoginScreen(),
    );
  }
}
