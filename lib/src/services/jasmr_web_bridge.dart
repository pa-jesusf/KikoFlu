import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 通过应用内 WebView 抓取 Japanese ASMR 页面。
///
/// 站点被 Cloudflare 保护，即使用户已经在验证页通过了人机验证，
/// 用 Dart 的 HTTP 客户端拿 `cf_clearance` 去请求也经常因为 TLS/浏览器指纹
/// 不一致而继续 403。这里改用一个不可见的 WebView 驻留站内，
/// 在页面上下文里用 `fetch()` 取 HTML —— 请求由真正的浏览器内核发出，
/// Cookie、UA、指纹都和用户手动验证时完全一致，不再依赖导出凭据。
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
  Future<void>? _starting;
  bool _ready = false;

  bool get isReady => _ready && _headless != null;

  Future<void> _ensureStarted() {
    if (_ready && _headless != null) return Future<void>.value();
    final pending = _starting;
    if (pending != null) return pending;
    final future = _start();
    _starting = future;
    return future.whenComplete(() {
      _starting = null;
    });
  }

  Future<void> _start() async {
    final ready = Completer<void>();
    final headless = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(_entryUrl)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        thirdPartyCookiesEnabled: true,
        sharedCookiesEnabled: true,
        isInspectable: false,
      ),
      onLoadStop: (controller, url) {
        if (!ready.isCompleted) ready.complete();
      },
      onReceivedError: (controller, request, error) {
        // 主文档加载失败（例如断网）时尽快让调用方拿到错误并回退。
        if (request.isForMainFrame == true && !ready.isCompleted) {
          ready.completeError(
            StateError('WebView load failed: ${error.description}'),
          );
        }
      },
    );
    _headless = headless;
    try {
      await headless.run();
      await ready.future.timeout(const Duration(seconds: 40));
      _ready = true;
    } catch (_) {
      _ready = false;
      try {
        await headless.dispose();
      } catch (_) {}
      if (identical(_headless, headless)) _headless = null;
      rethrow;
    }
  }

  /// 在站内页面上下文执行 fetch，返回响应状态码、最终 URL 和 HTML 文本。
  Future<JasmrFetchedPage> fetch(String url) async {
    await _ensureStarted();
    final controller = _headless?.webViewController;
    if (controller == null) {
      throw StateError('Japanese ASMR WebView bridge is not ready');
    }

    final result = await controller
        .callAsyncJavaScript(
          functionBody: r'''
            try {
              const resp = await fetch(url, {
                method: 'GET',
                credentials: 'include',
                redirect: 'follow',
                cache: 'no-store',
                headers: {
                  'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
                  'Accept-Language': 'en-US,en;q=0.9,ja;q=0.8,zh-CN;q=0.7'
                }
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
}
