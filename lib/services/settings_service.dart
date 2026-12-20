import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

class SettingsService {
  static const _keyApiKey = 'local_api_key';
  static const _keyPort = 'local_api_port';
  static const _keyEnabled = 'local_api_enabled';

  static const int defaultPort = 8787;

  Future<SharedPreferences> get _prefs async => SharedPreferences.getInstance();

  Future<String> getOrCreateApiKey() async {
    final p = await _prefs;
    final existing = p.getString(_keyApiKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final key = _generateKey();
    await p.setString(_keyApiKey, key);
    return key;
  }

  Future<String> regenerateApiKey() async {
    final p = await _prefs;
    final key = _generateKey();
    await p.setString(_keyApiKey, key);
    return key;
  }

  Future<void> setApiKeyValue(String key) async {
    final p = await _prefs;
    await p.setString(_keyApiKey, key);
  }

  Future<int> getPort() async {
    final p = await _prefs;
    return p.getInt(_keyPort) ?? defaultPort;
  }

  Future<void> setPort(int port) async {
    final p = await _prefs;
    await p.setInt(_keyPort, port);
  }

  Future<bool> getEnabled() async {
    final p = await _prefs;
    return p.getBool(_keyEnabled) ?? false;
  }

  Future<void> setEnabled(bool value) async {
    final p = await _prefs;
    await p.setBool(_keyEnabled, value);
  }

  String _generateKey() {
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final rand = Random.secure();
    final suffix = List.generate(40, (_) => chars[rand.nextInt(chars.length)]).join();
    return 'nb_$suffix';
  }
}
