import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

enum UploadOrder {
  newestFirst('newest', 'Newest First'),
  oldestFirst('oldest', 'Oldest First');

  const UploadOrder(this.key, this.label);

  final String key;
  final String label;

  static UploadOrder fromKey(String? value) {
    return UploadOrder.values.firstWhere(
      (e) => e.key == value,
      orElse: () => UploadOrder.newestFirst,
    );
  }
}

enum BackupMode {
  auto('auto', 'Auto Sync'),
  manual('manual', 'Manual Backup');

  const BackupMode(this.key, this.label);

  final String key;
  final String label;

  static BackupMode fromKey(String? value) {
    return BackupMode.values.firstWhere(
      (e) => e.key == value,
      orElse: () => BackupMode.auto,
    );
  }
}

enum AutoSyncInterval {
  every15Min('15m', '15 min', Duration(minutes: 15)),
  daily('daily', 'Daily', Duration(days: 1)),
  weekly('weekly', 'Weekly', Duration(days: 7)),
  monthly('monthly', 'Monthly', Duration(days: 30));

  const AutoSyncInterval(this.key, this.label, this.duration);

  final String key;
  final String label;
  final Duration duration;

  static AutoSyncInterval fromKey(String? value) {
    return AutoSyncInterval.values.firstWhere(
      (e) => e.key == value,
      orElse: () => AutoSyncInterval.every15Min,
    );
  }
}

class AppPrefs {
  static const String _keyBotToken = 'bot_token';
  static const String _keyBotUsername = 'bot_username';
  static const String _keyBotName = 'bot_name';
  static const String _keyAuthToken = 'auth_token';
  static const String _keyTgUserId = 'tg_user_id';
  static const String _keyTgDisplayName = 'tg_display_name';
  static const String _keyLastUpdateOffset = 'last_update_offset';
  static const String _keyWifiOnly = 'wifi_only';
  static const String _keyUploadOrder = 'upload_order';
  static const String _keyBackupMode = 'backup_mode';
  static const String _keyAutoSyncInterval = 'auto_sync_interval';
  static const String _keyTgApiBaseUrl = 'tg_api_base_url';
  static const String _keyLastNetworkError = 'last_network_error';

  static const String defaultTgApiBaseUrl = 'https://api.telegram.org';

  final SharedPreferences _prefs;

  AppPrefs._(this._prefs);

  static Future<AppPrefs> load() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return AppPrefs._(prefs);
  }

  String? get botToken => _prefs.getString(_keyBotToken);
  String? get botUsername => _prefs.getString(_keyBotUsername);
  String? get botName => _prefs.getString(_keyBotName);
  String? get authToken => _prefs.getString(_keyAuthToken);
  int? get tgUserId => _prefs.getInt(_keyTgUserId);
  String? get tgDisplayName => _prefs.getString(_keyTgDisplayName);
  int? get lastUpdateOffset => _prefs.getInt(_keyLastUpdateOffset);
  bool get wifiOnly => _prefs.getBool(_keyWifiOnly) ?? true;
  UploadOrder get uploadOrder =>
      UploadOrder.fromKey(_prefs.getString(_keyUploadOrder));
  BackupMode get backupMode =>
      BackupMode.fromKey(_prefs.getString(_keyBackupMode));
  AutoSyncInterval get autoSyncInterval =>
      AutoSyncInterval.fromKey(_prefs.getString(_keyAutoSyncInterval));
  String? get lastNetworkError => _prefs.getString(_keyLastNetworkError);

  bool get hasBot =>
      botToken != null &&
      botToken!.isNotEmpty &&
      botUsername != null &&
      botUsername!.isNotEmpty;

  bool get isAccountLinked => tgUserId != null;

  String get tgApiBaseUrl {
    final saved = _prefs.getString(_keyTgApiBaseUrl);
    if (saved == null || saved.trim().isEmpty) {
      return defaultTgApiBaseUrl;
    }
    return saved.trim().replaceAll(RegExp(r'/+$'), '');
  }

  Future<String> ensureAuthToken() async {
    final existing = authToken;
    if (existing != null && existing.isNotEmpty) {
      return existing;
    }
    final bytes = List<int>.generate(16, (_) => Random.secure().nextInt(256));
    final generated = base64UrlEncode(bytes).replaceAll('=', '');
    await _prefs.setString(_keyAuthToken, generated);
    return generated;
  }

  Future<void> saveBot({
    required String botToken,
    required String botUsername,
    String? botName,
  }) async {
    await _prefs.setString(_keyBotToken, botToken.trim());
    await _prefs.setString(
      _keyBotUsername,
      botUsername.trim().replaceFirst(RegExp(r'^@'), ''),
    );
    if (botName != null && botName.isNotEmpty) {
      await _prefs.setString(_keyBotName, botName);
    }
  }

  Future<void> clearBot() async {
    await _prefs.remove(_keyBotToken);
    await _prefs.remove(_keyBotUsername);
    await _prefs.remove(_keyBotName);
    await _prefs.remove(_keyLastUpdateOffset);
    await _prefs.remove(_keyLastNetworkError);
    await clearAccountLink();
  }

  Future<void> saveLinkedAccount({
    required int tgUserId,
    String? displayName,
  }) async {
    await _prefs.setInt(_keyTgUserId, tgUserId);
    if (displayName != null && displayName.isNotEmpty) {
      await _prefs.setString(_keyTgDisplayName, displayName);
    }
  }

  Future<void> clearAccountLink() async {
    await _prefs.remove(_keyAuthToken);
    await _prefs.remove(_keyTgUserId);
    await _prefs.remove(_keyTgDisplayName);
  }

  Future<void> setLastUpdateOffset(int offset) async {
    await _prefs.setInt(_keyLastUpdateOffset, offset);
  }

  Future<void> setWifiOnly(bool value) async {
    await _prefs.setBool(_keyWifiOnly, value);
  }

  Future<void> setUploadOrder(UploadOrder order) async {
    await _prefs.setString(_keyUploadOrder, order.key);
  }

  Future<void> setBackupMode(BackupMode mode) async {
    await _prefs.setString(_keyBackupMode, mode.key);
  }

  Future<void> setAutoSyncInterval(AutoSyncInterval interval) async {
    await _prefs.setString(_keyAutoSyncInterval, interval.key);
  }

  Future<void> setTgApiBaseUrl(String url) async {
    final cleaned = url.trim().replaceAll(RegExp(r'/+$'), '');
    if (cleaned.isEmpty) {
      await _prefs.remove(_keyTgApiBaseUrl);
    } else {
      await _prefs.setString(_keyTgApiBaseUrl, cleaned);
    }
  }

  Future<void> setLastNetworkError(String? message) async {
    final cleaned = message?.trim();
    if (cleaned == null || cleaned.isEmpty) {
      await _prefs.remove(_keyLastNetworkError);
    } else {
      await _prefs.setString(_keyLastNetworkError, cleaned);
    }
  }
}
