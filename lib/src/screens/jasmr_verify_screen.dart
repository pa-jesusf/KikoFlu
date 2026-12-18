import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/jasmr_providers.dart';
import '../services/jasmr_api_service.dart';
import '../services/jasmr_session.dart';
import '../utils/snackbar_util.dart';
import '../widgets/settings_section.dart';

/// Japanese ASMR 站点验证（Cloudflare）。
///
/// 在应用内浏览器打开 japaneseasmr.com，用户通过 Cloudflare 人机验证后，
/// 从 WebView 的 Cookie 库里读出 `cf_clearance` 以及浏览器 UA 一并保存，
/// 之后所有站点请求都带上这组凭据，搜索/详情就不会再 403。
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
    if (!mounted) return;
    _refreshJasmrData();
    setState(() {});
    SnackBarUtil.showSuccess(context, s.jasmrVerifyPassed);
  }

  Future<void> _clear() async {
    await JasmrSession.clear();
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final savedAt = JasmrSession.savedAt;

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
                    JasmrSession.hasClearance
                        ? Icons.verified_user
                        : Icons.gpp_maybe_outlined,
                    color: JasmrSession.hasClearance
                        ? theme.colorScheme.primary
                        : theme.colorScheme.error,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      JasmrSession.hasClearance && savedAt != null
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
              if (JasmrSession.hasClearance)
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

/// 应用内验证页：打开 japaneseasmr.com，等 Cloudflare 放行后抓取 Cookie。
class _JasmrWebVerifyPage extends StatefulWidget {
  const _JasmrWebVerifyPage();

  @override
  State<_JasmrWebVerifyPage> createState() => _JasmrWebVerifyPageState();
}

class _JasmrWebVerifyPageState extends State<_JasmrWebVerifyPage> {
  bool _captured = false;
  String? _hint;

  Future<void> _tryCaptureCookies(InAppWebViewController controller) async {
    if (_captured) return;
    final s = S.of(context);
    try {
      final cookies = await CookieManager.instance().getCookies(
        url: WebUri(JasmrApiService.baseUrl),
      );
      final cf = cookies.where((c) => c.name == 'cf_clearance').toList();
      if (cf.isEmpty) {
        if (mounted && _hint != s.jasmrVerifyNotPassed) {
          setState(() => _hint = s.jasmrVerifyNotPassed);
        }
        return;
      }
      final cookieHeader = cookies
          .where((c) => c.value.isNotEmpty)
          .map((c) => '${c.name}=${c.value}')
          .join('; ');
      String? ua;
      try {
        final result = await controller.evaluateJavascript(
          source: 'navigator.userAgent',
        );
        if (result is String && result.trim().isNotEmpty) {
          ua = result.trim();
        }
      } catch (_) {
        // 取不到 UA 时使用默认桌面 Chrome UA。
      }
      await JasmrSession.save(
        cookie: cookieHeader,
        userAgent: ua ?? JasmrApiService.browserUserAgent,
      );
      if (!mounted) return;
      _captured = true;
      Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) {
        setState(() => _hint = s.jasmrVerifyNotPassed);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(s.jasmrVerify),
        actions: [
          if (_captured)
            const Padding(
              padding: EdgeInsets.only(right: 12),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_hint != null)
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
            child: InAppWebView(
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
              onLoadStop: (controller, url) async {
                await _tryCaptureCookies(controller);
              },
            ),
          ),
        ],
      ),
    );
  }
}
