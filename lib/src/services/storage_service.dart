import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'log_service.dart';

class StorageService {
  static late Box _settingsBox;
  static late Box _userBox;
  static late Box _cacheBox;
  static late SharedPreferences _prefs;

  static Future<void> init() async {
    // Initialize Hive boxes
    _settingsBox = await Hive.openBox('settings');
    _userBox = await Hive.openBox('users');
    _cacheBox = await Hive.openBox('cache');

    // Initialize SharedPreferences
    _prefs = await SharedPreferences.getInstance();
  }

  // Settings
  static Future<void> setSetting(String key, dynamic value) async {
    await _settingsBox.put(key, value);
  }

  static T? getSetting<T>(String key, {T? defaultValue}) {
    return _settingsBox.get(key, defaultValue: defaultValue) as T?;
  }

  static Future<void> removeSetting(String key) async {
    await _settingsBox.delete(key);
  }

  // User data
  static Future<void> setUser(String key, dynamic value) async {
    await _userBox.put(key, value);
  }

  static T? getUser<T>(String key, {T? defaultValue}) {
    return _userBox.get(key, defaultValue: defaultValue) as T?;
  }

  static Future<void> removeUser(String key) async {
    await _userBox.delete(key);
  }

  static List<String> getAllUserKeys() {
    return _userBox.keys.cast<String>().toList();
  }

  // Cache
  static Future<void> setCache(String key, dynamic value) async {
    await _cacheBox.put(key, value);
  }

  static T? getCache<T>(String key, {T? defaultValue}) {
    return _cacheBox.get(key, defaultValue: defaultValue) as T?;
  }

  static Future<void> removeCache(String key) async {
    await _cacheBox.delete(key);
  }

  static Future<void> clearCache() async {
    await _cacheBox.clear();
  }

  // SharedPreferences methods
  static Future<void> setString(String key, String value) async {
    await _prefs.setString(key, value);
  }

  /// 切换目录或会话时需要检查持久化结果。
  static Future<void> saveStringChecked(String key, String? value) async {
    try {
      final saved = value == null
          ? await _prefs.remove(key)
          : await _prefs.setString(key, value);
      if (!saved) throw StateError('保存设置失败: $key');
    } catch (_) {
      await _prefs.reload();
      rethrow;
    }
  }

  static Map<String, String?>? _previousSession;

  /// 登录发布期间播放和下载仍读取完整的旧会话。令牌最后落盘，
  /// 进程在改写地址时中断也不会使用旧令牌访问新服务器。
  static Future<void> saveSession(
    Map<String, String?> fields,
    Future<void> Function() activate,
  ) async {
    if (_previousSession != null) throw StateError('正在切换会话');
    final previous = {for (final key in fields.keys) key: _prefs.getString(key)};
    _previousSession = previous;
    Future<void> write(Map<String, String?> values) async {
      if (_prefs.getString('auth_token') != null) {
        await saveStringChecked('auth_token', null);
      }
      for (final entry in values.entries) {
        if (entry.key != 'auth_token' && _prefs.getString(entry.key) != entry.value) {
          await saveStringChecked(entry.key, entry.value);
        }
      }
      if (values['auth_token'] != null) {
        await saveStringChecked('auth_token', values['auth_token']);
      }
    }

    try {
      await write(fields);
      await activate();
    } catch (_) {
      await write(previous);
      rethrow;
    } finally {
      _previousSession = null;
    }
  }

  static String? getString(String key) {
    final previous = _previousSession;
    if (previous != null && previous.containsKey(key)) return previous[key];
    return _prefs.getString(key);
  }

  static Future<void> setBool(String key, bool value) async {
    await _prefs.setBool(key, value);
  }

  static bool? getBool(String key) {
    return _prefs.getBool(key);
  }

  static Future<void> setInt(String key, int value) async {
    await _prefs.setInt(key, value);
  }

  static int? getInt(String key) {
    return _prefs.getInt(key);
  }

  static Future<void> remove(String key) async {
    await _prefs.remove(key);
  }

  static Future<void> clear() async {
    await _prefs.clear();
  }

  // Get SharedPreferences instance
  static Future<SharedPreferences> getPrefs() async {
    return _prefs;
  }

  // JSON Map methods for complex objects
  static Future<void> setMap(String key, Map<String, dynamic> value) async {
    await _prefs.setString(key, jsonEncode(value));
  }

  static Map<String, dynamic>? getMap(String key) {
    final jsonString = getString(key);
    if (jsonString != null) {
      try {
        return jsonDecode(jsonString) as Map<String, dynamic>;
      } catch (e) {
        logOutput('Error decoding JSON for key $key: $e');
        return null;
      }
    }
    return null;
  }

  /// Returns HTTP headers with server cookie if configured.
  /// Only includes the Cookie header when a non-empty value exists.
  static Map<String, String> get serverCookieHeaders {
    final cookie = getString('server_cookie');
    if (cookie != null && cookie.isNotEmpty) {
      return {'Cookie': cookie};
    }
    return {};
  }
}
