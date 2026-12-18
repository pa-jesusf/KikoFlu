import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 通过应用内 WebView 抓取 Japanese ASMR 页面。
///
/// 站点被 Cloudflare 保护：用普通 HTTP 客户端（即使带上 cf_clearance）
/// 也经常因为 TLS/浏览器指纹不一致继续 403。这里用一个不可见的 WebView
/// 驻留站内，抓取时在已通过验证的页面上下文里用 `fetch()` 取 HTML ——
/// 请求由真正的浏览器内核发出，Cookie、UA、指纹都和用户手动验证时一致。
class JasmrFetchedPage {
  final int status;
  final String url;
  final String body;

  const JasmrFetchedPage({
    required this.status,
    required this.url,
    required this.body,
  });
}

class JasmrWebBridge {
  JasmrWebBridge._();

  static final JasmrWebBridge instance = JasmrWebBridge._();

  static const String _entryUrl = 'https://japaneseasmr.com/';

  HeadlessInAppWebView? _headless;
  InAppWebViewController? _controller;
  Future<void>? _starting;
  bool _ready = false;
  int _generation = 0;
  Future<void> _tail = Future<void>.value();

  bool get isReady => _ready && _headless != null;

  static WebViewEnvironment? _sharedEnvironment;

  /// Windows 端让验证页和后台抓取共用一个 WebView2 环境（同一份 Cookie 罐）。
  /// iOS/Android 不需要显式环境，返回 null 即可。
  static WebViewEnvironment? get sharedEnvironment => _sharedEnvironment;

  static Future<WebViewEnvironment?> ensureSharedEnvironment() async {
    if (!Platform.isWindows) return null;
    if (_sharedEnvironment != null) return _sharedEnvironment;
    try {
      _sharedEnvironment = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(),
      );
    } catch (_) {
      _sharedEnvironment = null;
    }
    return _sharedEnvironment;
  }

  static bool _isChallengeTitle(String title) {
    final t = title.toLowerCase();
    return t.contains('just a moment') ||
        t.contains('attention required') ||
        t.contains('checking your browser') ||
        t.contains('one more step') ||
        t.contains('请稍候');
  }

  static bool _isChallengeHtml(String body) {
    // 注意：正常页面也会引用 Cloudflare 的 challenge-platform 脚本，
    // 不能用它判断挑战页，必须看挑战页特有的标题/标记。
    final lower = body.toLowerCase();
    return lower.contains('<title>just a moment') ||
        lower.contains('<title>attention required! | cloudflare') ||
        body.contains('cf-browser-verification') ||
        body.contains('cf-challenge-running') ||
        lower.contains('checking if the site connection is secure');
  }

  Future<Map<String, dynamic>?> _readPageState(
    InAppWebViewController controller,
  ) async {
    try {
      final raw = await controller
          .evaluateJavascript(
            source:
                'JSON.stringify({title: document.title, href: location.href, ready: document.readyState})',
          )
          .timeout(const Duration(seconds: 10));
      dynamic data = raw;
      if (data is String) {
        data = jsonDecode(data);
      }
      if (data is String) {
        data = jsonDecode(data);
      }
      if (data is Map) return Map<String, dynamic>.from(data);
    } catch (_) {}
    return null;
  }

  static bool _isNormalSiteState(Map<String, dynamic>? state) {
    if (state == null) return false;
    final href = (state['href'] ?? '').toString();
    final title = (state['title'] ?? '').toString();
    final ready = (state['ready'] ?? '').toString();
    return href.contains('japaneseasmr.com') &&
        !_isChallengeTitle(title) &&
        (ready.isEmpty || ready == 'complete');
  }

  /// 轮询隐藏 WebView，直到页面真正进入站点正常页面（不是 CF 挑战页）。
  Future<bool> _waitUntilNormalPage({required Duration timeout}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final controller = _controller;
      if (controller != null) {
        final state = await _readPageState(controller);
        if (_isNormalSiteState(state)) return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  /// 重置后台抓取会话（验证页重新通过、手动保存/清除 Cookie 后调用），
  /// 丢弃可能卡在旧挑战页上的隐藏 WebView，下次抓取会用新会话重新建立。
  Future<void> reset() async {
    _generation++;
    _ready = false;
    _controller = null;
    _starting = null;
    final old = _headless;
    _headless = null;
    if (old != null) {
      try {
        await old.dispose();
      } catch (_) {}
    }
  }

  Future<void> _ensureStarted() {
    if (_ready && _headless != null) return Future<void>.value();
    final pending = _starting;
    if (pending != null) return pending;
    final gen = _generation;
    final future = _start(gen);
    _starting = future;
    return future.whenComplete(() {
      if (identical(_starting, future)) _starting = null;
    });
  }

  Future<void> _start(int gen) async {
    final sharedEnv = await ensureSharedEnvironment();
    if (gen != _generation) {
      throw StateError('Japanese ASMR bridge was reset');
    }
    final headless = HeadlessInAppWebView(
      webViewEnvironment: sharedEnv,
      initialUrlRequest: URLRequest(url: WebUri(_entryUrl)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        thirdPartyCookiesEnabled: true,
        sharedCookiesEnabled: true,
        isInspectable: false,
      ),
      onWebViewCreated: (controller) {
        _controller = controller;
      },
      onLoadStop: (controller, url) {
        _controller = controller;
      },
    );
    if (gen != _generation) {
      throw StateError('Japanese ASMR bridge was reset');
    }
    _headless = headless;
    _controller = null;
    try {
      await headless.run();
      if (gen != _generation) {
        throw StateError('Japanese ASMR bridge was reset');
      }
      final ok = await _waitUntilNormalPage(
        timeout: const Duration(seconds: 20),
      );
      if (gen != _generation) {
        throw StateError('Japanese ASMR bridge was reset');
      }
      if (!ok) {
        throw StateError('Japanese ASMR WebView did not reach a normal page');
      }
      // 给 Cloudflare 一点时间把会话 Cookie 落稳，避免紧接着的 fetch 抢跑。
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (gen != _generation) {
        throw StateError('Japanese ASMR bridge was reset');
      }
      _ready = true;
    } catch (_) {
      _ready = false;
      if (identical(_headless, headless)) {
        _controller = null;
        _headless = null;
      }
      try {
        await headless.dispose();
      } catch (_) {}
      rethrow;
    }
  }

  Future<JasmrFetchedPage> _fetchOnce(String url) async {
    final controller = _controller;
    if (controller == null) {
      throw StateError('Japanese ASMR WebView bridge is not ready');
    }

    final result = await controller
        .callAsyncJavaScript(
          functionBody: r'''
            try {
              const resp = await fetch(url, {
                credentials: 'include',
                cache: 'no-store'
              });
              const text = await resp.text();
              return JSON.stringify({ status: resp.status, url: resp.url || url, text: text });
            } catch (e) {
              return JSON.stringify({ error: String(e) });
            }
          ''',
          arguments: {'url': url},
        )
        .timeout(const Duration(seconds: 35));

    if (result?.error != null) {
      throw StateError('JS error: ${result!.error}');
    }

    dynamic value = result?.value;
    // 某些平台会把返回值再 JSON 编码一层。
    if (value is String) {
      try {
        value = jsonDecode(value);
      } catch (_) {}
    }

    if (value is Map) {
      final map = Map<String, dynamic>.from(value);
      if (map['error'] != null) {
        throw StateError('fetch failed: ${map['error']}');
      }
      return JasmrFetchedPage(
        status: (map['status'] as num?)?.toInt() ?? 0,
        url: (map['url'] ?? url).toString(),
        body: (map['text'] ?? '').toString(),
      );
    }

    throw StateError(
      'Unexpected WebView fetch result type: ${value.runtimeType}',
    );
  }

  static bool _isChallenged(JasmrFetchedPage page) {
    return page.status == 403 ||
        page.status == 503 ||
        _isChallengeHtml(page.body);
  }

  /// 串行执行抓取，避免多个并发请求互相干扰。
  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// 让隐藏 WebView 重新加载站点首页，等 Cloudflare 自动放行。
  Future<bool> _reloadHome() async {
    final controller = _controller;
    if (controller == null) return false;
    try {
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(_entryUrl)));
    } catch (_) {}
    return _waitUntilNormalPage(timeout: const Duration(seconds: 10));
  }

  /// 在站内页面上下文执行 fetch，返回响应状态码、最终 URL 和 HTML 文本。
  Future<JasmrFetchedPage> fetch(String url) async {
    await _ensureStarted();
    return _serialized(() async {
      var page = await _fetchOnce(url);
      if (!_isChallenged(page)) return page;

      // 偶尔被 Cloudflare 挑战：等会话生效后重试一次。
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      page = await _fetchOnce(url);
      if (!_isChallenged(page)) return page;

      // 仍然被挑战：重新加载一次首页让浏览器刷新会话，再试一次。
      final homeOk = await _reloadHome();
      if (homeOk) {
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        page = await _fetchOnce(url);
      }
      return page;
    });
  }
}
