import 'package:shared_preferences/shared_preferences.dart';

/// Japanese ASMR 站点会话（Cloudflare 人机验证通过后的凭据）。
///
/// 站点被 Cloudflare 托管，直接发 HTTP 请求经常返回 403 / 验证页。
/// 用户在应用内浏览器完成一次验证后，会产生 `cf_clearance` Cookie；
/// 该 Cookie 与发起请求时的 User-Agent 绑定，所以两者必须成对保存、成对使用。
class JasmrSession {
  static const String _kCookie = 'jasmr_cf_cookie';
  static const String _kUserAgent = 'jasmr_cf_user_agent';
  static const String _kSavedAt = 'jasmr_cf_saved_at';

  static bool _loaded = false;
  static String? _cookie;
  static String? _userAgent;
  static int? _savedAt;

  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _cookie = prefs.getString(_kCookie);
      _userAgent = prefs.getString(_kUserAgent);
      _savedAt = prefs.getInt(_kSavedAt);
    } catch (_) {
      // 读取失败视为未保存会话。
    }
    _loaded = true;
  }

  static String? get cookie => _cookie;
  static String? get userAgent => _userAgent;
  static DateTime? get savedAt =>
      _savedAt == null ? null : DateTime.fromMillisecondsSinceEpoch(_savedAt!);

  static bool get hasClearance =>
      _cookie != null && _cookie!.contains('cf_clearance=');

  /// 保存从应用内浏览器拿到的 Cookie 头与 User-Agent。
  static Future<void> save({
    required String cookie,
    required String userAgent,
  }) async {
    _cookie = cookie;
    _userAgent = userAgent;
    _savedAt = DateTime.now().millisecondsSinceEpoch;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCookie, cookie);
    await prefs.setString(_kUserAgent, userAgent);
    await prefs.setInt(_kSavedAt, _savedAt!);
  }

  static Future<void> clear() async {
    _cookie = null;
    _userAgent = null;
    _savedAt = null;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kCookie);
    await prefs.remove(_kUserAgent);
    await prefs.remove(_kSavedAt);
  }

  /// 给站点域名（japaneseasmr.com）请求追加的请求头。
  /// 没有保存会话时返回空表，走默认请求头。
  static Map<String, String> get siteHeaders {
    final headers = <String, String>{};
    if (_cookie != null && _cookie!.isNotEmpty) {
      headers['Cookie'] = _cookie!;
    }
    if (_userAgent != null && _userAgent!.isNotEmpty) {
      headers['User-Agent'] = _userAgent!;
    }
    return headers;
  }

  /// 给封面图等媒体请求用的请求头：仅对站点自身域名附带会话 Cookie，
  /// 音频 CDN（weeab0o）不需要也不应拿到站点的 cf_clearance。
  static bool isSiteHost(String? url) {
    final host = Uri.tryParse(url ?? '')?.host ?? '';
    return host == 'japaneseasmr.com' || host.endsWith('.japaneseasmr.com');
  }
}
