import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/jasmr_providers.dart';
import '../services/jasmr_api_service.dart';
import '../services/jasmr_session.dart';
import '../services/jasmr_web_bridge.dart';
import '../utils/snackbar_util.dart';
import '../widgets/settings_section.dart';

/// Japanese ASMR 站点验证（Cloudflare）。
///
/// 在应用内浏览器打开 japaneseasmr.com，用户通过 Cloudflare 人机验证后，
/// 验证状态保存在 WebView 的 Cookie 库里（后续页面抓取直接由站内 WebView
/// 发起请求，天然带会话）；同时尽量把 `cf_clearance` Cookie 和 UA 导出到
/// 本地，供封面图等普通 HTTP 图片请求使用。
class JasmrVerifyScreen extends ConsumerStatefulWidget {
  const JasmrVerifyScreen({super.key});

  @override
  ConsumerState<JasmrVerifyScreen> createState() => _JasmrVerifyScreenState();
}

class _JasmrVerifyScreenState extends ConsumerState<JasmrVerifyScreen> {
  final TextEditingController _cookieController = TextEditingController();
  final TextEditingController _uaController = TextEditingController();
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await JasmrSession.ensureLoaded();
    if (!mounted) return;
    setState(() => _loaded = true);
  }

  @override
  void dispose() {
    _cookieController.dispose();
    _uaController.dispose();
    super.dispose();
  }

  void _refreshJasmrData() {
    ref.invalidate(jasmrDetailProvider);
    ref.invalidate(jasmrSearchProvider);
    ref.read(jasmrBrowseProvider.notifier).refresh();
  }

  Future<void> _openVerifyPage() async {
    final s = S.of(context);
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const _JasmrWebVerifyPage()),
    );
    if (!mounted) return;
    await _init();
    if (!mounted) return;
    if (ok == true) {
      _refreshJasmrData();
      SnackBarUtil.showSuccess(context, s.jasmrVerifyPassed);
    }
  }

  Future<void> _saveManual() async {
    final s = S.of(context);
    final cookie = _cookieController.text.trim();
    if (!cookie.contains('cf_clearance=')) {
      SnackBarUtil.showWarning(context, s.jasmrVerifyNeedCookie);
      return;
    }
    final ua = _uaController.text.trim();
    await JasmrSession.save(
      cookie: cookie,
      userAgent: ua.isEmpty ? JasmrApiService.browserUserAgent : ua,
    );
    await JasmrWebBridge.instance.reset();
    if (!mounted) return;
    _refreshJasmrData();
    setState(() {});
    SnackBarUtil.showSuccess(context, s.jasmrVerifyPassed);
  }

  Future<void> _clear() async {
    await JasmrSession.clear();
    await JasmrWebBridge.instance.reset();
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final savedAt = JasmrSession.savedAt;
    final hasSession = savedAt != null;

    return SettingsSubpageScaffold(
      title: s.jasmrVerify,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
            child: Text(
              s.jasmrVerifySubtitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          SettingsSectionCard(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Icon(
                    hasSession ? Icons.verified_user : Icons.gpp_maybe_outlined,
                    color: hasSession
                        ? theme.colorScheme.primary
                        : theme.colorScheme.error,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      hasSession
                          ? s.jasmrVerifySavedAt(
                              '${savedAt.year}-${savedAt.month.toString().padLeft(2, '0')}-'
                              '${savedAt.day.toString().padLeft(2, '0')} '
                              '${savedAt.hour.toString().padLeft(2, '0')}:'
                              '${savedAt.minute.toString().padLeft(2, '0')}',
                            )
                          : s.jasmrVerifyNoSession,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          SettingsSectionList(
            children: [
              ListTile(
                leading: const Icon(Icons.open_in_browser),
                title: Text(s.jasmrVerifyOpen),
                trailing: const Icon(Icons.chevron_right),
                onTap: _openVerifyPage,
              ),
              if (hasSession)
                ListTile(
                  leading: const Icon(Icons.delete_outline),
                  title: Text(s.jasmrVerifyClear),
                  onTap: _clear,
                ),
            ],
          ),
          const SizedBox(height: 20),
          Text(s.jasmrVerifyManual, style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          TextField(
            controller: _cookieController,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              hintText: s.jasmrVerifyCookieHint,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _uaController,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              hintText: s.jasmrVerifyUaHint,
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _loaded ? _saveManual : null,
            child: Text(s.save),
          ),
        ],
      ),
    );
  }
}

/// 应用内验证页：打开 japaneseasmr.com，等 Cloudflare 放行后记录会话。
class _JasmrWebVerifyPage extends StatefulWidget {
  const _JasmrWebVerifyPage();

  @override
  State<_JasmrWebVerifyPage> createState() => _JasmrWebVerifyPageState();
}

class _JasmrWebVerifyPageState extends State<_JasmrWebVerifyPage> {
  InAppWebViewController? _controller;
  WebViewEnvironment? _environment;
  Timer? _timer;
  bool _checking = false;
  bool _passed = false;
  int _normalTicks = 0;
  String? _hint;

  @override
  void initState() {
    super.initState();
    JasmrWebBridge.ensureSharedEnvironment().then((env) {
      if (mounted) setState(() => _environment = env);
    });
    // CF 放行后页面可能不会再触发 onLoadStop，这里定时轮询页面状态。
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      final c = _controller;
      if (c != null && !_passed) _tryCaptureCookies(c);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static bool _isChallengeTitle(String title) {
    final t = title.toLowerCase();
    return t.contains('just a moment') ||
        t.contains('attention required') ||
        t.contains('checking your browser') ||
        t.contains('one more step') ||
        t.contains('请稍候');
  }

  String _stripQuotes(String value) {
    var v = value.trim();
    while (v.length >= 2 &&
        ((v.startsWith('"') && v.endsWith('"')) ||
            (v.startsWith("'") && v.endsWith("'")))) {
      v = v.substring(1, v.length - 1).trim();
    }
    return v;
  }

  Future<Map<String, dynamic>?> _readPageState(
    InAppWebViewController controller,
  ) async {
    try {
      final raw = await controller.evaluateJavascript(
        source:
            'JSON.stringify({title: document.title, href: location.href, ready: document.readyState})',
      );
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

  Future<void> _tryCaptureCookies(InAppWebViewController controller) async {
    if (_checking || _passed || !mounted) return;
    _checking = true;
    final s = S.of(context);
    try {
      final state = await _readPageState(controller);
      final href = (state?['href'] ?? '').toString();
      final title = (state?['title'] ?? '').toString();
      final ready = (state?['ready'] ?? '').toString();
      // 还没进入站点页面，或仍停留在 Cloudflare 挑战页，继续等。
      if (!href.contains('japaneseasmr.com') ||
          _isChallengeTitle(title) ||
          (ready.isNotEmpty && ready != 'complete')) {
        _normalTicks = 0;
        if (mounted && _hint != s.jasmrVerifyNotPassed) {
          setState(() => _hint = s.jasmrVerifyNotPassed);
        }
        return;
      }
      // 连续两次轮询都确认是正常站点页面才算真正放行，避免挑战页切换瞬间误判。
      _normalTicks++;
      if (_normalTicks < 2) return;

      // 页面已经正常放行：尽量导出 Cookie（失败也不影响 WebView 会话本身）。
      var cookieHeader = '';
      try {
        final cookies = await CookieManager.instance(
          webViewEnvironment: _environment,
        ).getCookies(url: WebUri(JasmrApiService.baseUrl));
        cookieHeader = cookies
            .where((c) => c.value.isNotEmpty)
            .map((c) => '${c.name}=${c.value}')
            .join('; ');
      } catch (_) {}

      String? ua;
      try {
        final result = await controller.evaluateJavascript(
          source: 'navigator.userAgent',
        );
        if (result is String && result.trim().isNotEmpty) {
          ua = _stripQuotes(result);
        }
      } catch (_) {}

      await JasmrSession.save(
        cookie: cookieHeader,
        userAgent: ua ?? JasmrApiService.browserUserAgent,
      );
      // 丢弃可能还卡在旧挑战页上的后台 WebView，下一次抓取用新会话重建。
      await JasmrWebBridge.instance.reset();
      if (!mounted) return;
      _passed = true;
      _timer?.cancel();
      Navigator.of(context).pop(true);
    } catch (_) {
      // 忽略单次检查异常，下一轮继续。
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.jasmrVerify)),
      body: Column(
        children: [
          if (_hint != null && !_passed)
            Container(
              width: double.infinity,
              color: theme.colorScheme.surfaceContainerHighest,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(
                _hint!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          Expanded(
            child: Platform.isWindows && _environment == null
                ? const Center(child: CircularProgressIndicator())
                : InAppWebView(
                    webViewEnvironment: _environment,
                    initialUrlRequest: URLRequest(
                      url: WebUri(JasmrApiService.baseUrl),
                    ),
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
                    onLoadStop: (controller, url) async {
                      _controller = controller;
                      await _tryCaptureCookies(controller);
                    },
                    onProgressChanged: (controller, progress) {
                      _controller = controller;
                      if (progress >= 100) {
                        _tryCaptureCookies(controller);
                      }
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
