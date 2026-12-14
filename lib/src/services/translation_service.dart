import 'dart:ui';
import 'package:crypto/crypto.dart';
import 'package:translator/translator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import 'dart:convert';
import 'youdao_translator.dart';
import 'microsoft_translator.dart';
import 'llm_translator.dart';
import 'log_service.dart';
import '../providers/settings_provider.dart';

final _log = LogService.instance;

class TranslationService {
  static final TranslationService _instance = TranslationService._internal();
  factory TranslationService() => _instance;
  TranslationService._internal() : _customTranslate = null;

  @visibleForTesting
  TranslationService.forTesting(this._customTranslate);
  final Future<String> Function(String text)? _customTranslate;

  final GoogleTranslator _googleTranslator = GoogleTranslator();
  final YoudaoTranslator _youdaoTranslator = YoudaoTranslator();
  final MicrosoftTranslator _microsoftTranslator = MicrosoftTranslator();
  final LLMTranslator _llmTranslator = LLMTranslator();
  static const String _cachePrefix = 'translation_cache_';

  Locale _getEffectiveLocaleFromPreferences(SharedPreferences prefs) {
    final language = prefs.getString('locale_language');
    if (language == null) {
      return PlatformDispatcher.instance.locale;
    }
    final script = prefs.getString('locale_script');
    return script != null
        ? Locale.fromSubtags(languageCode: language, scriptCode: script)
        : Locale(language);
  }

  _TranslationLanguageConfig _getLanguageConfig(
    SharedPreferences prefs,
    String selectedSource,
  ) {
    final appLocale = _getEffectiveLocaleFromPreferences(prefs);
    final preferences = TranslationLanguagePreferences(
      targetLanguage: TranslationTargetLanguage.fromValue(
        prefs.getString(
          TranslationLanguagePreferencesNotifier.keyTargetLanguage,
        ),
      ),
      customTargetLanguage:
          prefs.getString(
            TranslationLanguagePreferencesNotifier.keyCustomTargetLanguage,
          ) ??
          '',
    );

    return _TranslationLanguageConfig(
      preferences: preferences,
      allowCustomLanguage: selectedSource == TranslationSource.llm.value,
      targetLocale: preferences.targetLanguage.resolveLocale(appLocale),
    );
  }

  /// 判断 locale 是否是繁体中文
  bool _isTraditionalChinese(Locale locale) {
    return locale.scriptCode == 'Hant' ||
        locale.countryCode == 'TW' ||
        locale.countryCode == 'HK';
  }

  /// 获取 Google Translate 目标语言代码
  String _googleTargetLang(Locale locale) {
    if (locale.languageCode == 'zh') {
      return _isTraditionalChinese(locale) ? 'zh-tw' : 'zh-cn';
    }
    return locale.languageCode;
  }

  /// 获取有道翻译目标语言代码
  String _youdaoTargetLang(Locale locale) {
    if (locale.languageCode == 'zh') {
      return _isTraditionalChinese(locale) ? 'zh-CHT' : 'zh-CHS';
    }
    return locale.languageCode;
  }

  /// 获取 Microsoft 翻译目标语言代码
  String _microsoftTargetLang(Locale locale) {
    if (locale.languageCode == 'zh') {
      return _isTraditionalChinese(locale) ? 'zh-Hant' : 'zh-Hans';
    }
    return locale.languageCode;
  }

  /// 获取 LLM 翻译目标语言名称
  static String llmTargetLanguageName(Locale locale) {
    final isTraditional =
        locale.scriptCode == 'Hant' ||
        locale.countryCode == 'TW' ||
        locale.countryCode == 'HK';
    switch (locale.languageCode) {
      case 'zh':
        return isTraditional
            ? 'Traditional Chinese (zh-TW)'
            : 'Simplified Chinese (zh-CN)';
      case 'en':
        return 'English';
      case 'ja':
        return 'Japanese';
      case 'ru':
        return 'Russian';
      default:
        return locale.languageCode;
    }
  }

  /// 获取 LLM 默认 prompt（基于当前 locale）
  static String getDefaultLLMPrompt(
    Locale locale, {
    String? sourceLanguageName,
    String? targetLanguageName,
  }) {
    final langName = targetLanguageName ?? llmTargetLanguageName(locale);
    final sourceInstruction = sourceLanguageName == null
        ? ''
        : ' from $sourceLanguageName';
    return 'You are a professional translator. Translate the following text$sourceInstruction into $langName. Output ONLY the translated text without any explanations, notes, or markdown code blocks.';
  }

  static bool isGeneratedDefaultLLMPrompt(String prompt) {
    final trimmed = prompt.trim();
    return trimmed.startsWith(
          'You are a professional translator. Translate the following text',
        ) &&
        trimmed.contains(' into ') &&
        trimmed.endsWith(
          'Output ONLY the translated text without any explanations, notes, or markdown code blocks.',
        );
  }

  /// 获取当前 locale 对应的默认 LLM prompt
  Future<String> getDefaultLLMPromptForCurrentLocale() async {
    final prefs = await SharedPreferences.getInstance();
    final selectedSource = prefs.getString('translation_source') ?? 'google';
    final languageConfig = _getLanguageConfig(prefs, selectedSource);
    return getDefaultLLMPrompt(
      languageConfig.targetLocale,
      sourceLanguageName: languageConfig.llmSourceLanguageName(null),
      targetLanguageName: languageConfig.llmTargetLanguageName(),
    );
  }

  Future<Locale?> targetLocale() async {
    final prefs = await SharedPreferences.getInstance();
    final source = prefs.getString('translation_source') ?? 'google';
    final config = _getLanguageConfig(prefs, source);
    return config.llmTargetLanguageName() == null ? config.targetLocale : null;
  }

  final _pending = <String, Future<String>>{};

  /// 跨批翻译期间切换服务或语言时，停止后续请求，避免合并不同设置的译文。
  Future<bool Function()> captureSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final settings = _settingsIdentity(prefs);
    return () => _settingsIdentity(prefs) == settings;
  }

  String _settingsIdentity(SharedPreferences prefs) {
    final source = prefs.getString('translation_source') ?? 'google';
    final config = _getLanguageConfig(prefs, source);
    return jsonEncode([
      source,
      config.cacheTargetLang(),
      if (source == 'llm') ...[
        prefs.getString(LLMSettingsNotifier.apiUrlPreferenceKey),
        prefs.getString(LLMSettingsNotifier.apiProtocolPreferenceKey),
        prefs.getString(LLMSettingsNotifier.modelPreferenceKey),
        prefs.getString(LLMSettingsNotifier.promptPreferenceKey),
      ],
    ]);
  }

  /// 翻译文本到应用当前语言
  Future<String> translate(
    String text, {
    String? sourceLang,
    bool Function(String)? validate,
    bool Function()? shouldCache,
    bool Function()? settingsUnchanged,
  }) async {
    if (text.trim().isEmpty) return text;
    final prefs = await SharedPreferences.getInstance();
    final source = prefs.getString('translation_source') ?? 'google';
    final config = _getLanguageConfig(prefs, source);
    final identity = jsonEncode([
      _settingsIdentity(prefs),
      config.cacheSourceLang(sourceLang),
      text,
    ]);
    final key = '${_cachePrefix}v2_${sha256.convert(utf8.encode(identity))}';
    final cached = await _getCachedTranslation(key);
    if (settingsUnchanged?.call() == false) {
      throw StateError('翻译设置已更改，请重试');
    }
    if (cached != null && (validate == null || validate(cached))) return cached;

    // 同一字幕可由播放页和悬浮窗重复触发加载。共享进行中的请求，
    // 每个调用方仍按自己的段落结构校验结果。
    final pending = _pending.putIfAbsent(
      key,
      () => _request(text, sourceLang, source, config),
    );
    try {
      final result = await pending;
      if (result.trim().isEmpty ||
          result.trimLeft().startsWith('Error:') ||
          (validate != null && !validate(result))) {
        throw const FormatException('翻译服务返回的内容无效');
      }
      // 专名、数字等可能本就不需要翻译，保留显示但不缓存为成功译文。
      if (text.trim() != result.trim() && (shouldCache?.call() ?? true)) {
        await _cacheTranslation(key, result);
      }
      return result;
    } finally {
      if (identical(_pending[key], pending)) _pending.remove(key);
    }
  }

  Future<String> _request(
    String text,
    String? sourceLang,
    String source,
    _TranslationLanguageConfig config,
  ) async {
    final targetLocale = config.targetLocale;
    final String result;
    if (_customTranslate != null) {
      result = await _customTranslate(text);
    } else if (source == 'youdao') {
      result = await _youdaoTranslator.translate(
        text,
        sourceLang: config.youdaoSourceLang(sourceLang),
        targetLang: _youdaoTargetLang(targetLocale),
      );
    } else if (source == 'microsoft') {
      result = await _microsoftTranslator.translate(
        text,
        sourceLang: config.microsoftSourceLang(sourceLang),
        targetLang: _microsoftTargetLang(targetLocale),
      );
    } else if (source == 'llm') {
      result = await _llmTranslator.translate(
        text,
        sourceLang: config.llmSourceLanguageName(sourceLang),
        locale: targetLocale,
        sourceLanguageName: config.llmSourceLanguageName(sourceLang),
        targetLanguageName: config.llmTargetLanguageName(),
      );
    } else {
      result = (await _googleTranslator.translate(
        text,
        from: config.googleSourceLang(sourceLang),
        to: _googleTargetLang(targetLocale),
      )).text;
    }
    return result;
  }

  /// 批量翻译
  Future<List<String>> translateBatch(
    List<String> texts, {
    String? sourceLang,
  }) async {
    if (texts.isEmpty) return [];

    // 获取并发设置
    final prefs = await SharedPreferences.getInstance();
    final source = prefs.getString('translation_source') ?? 'google';
    int concurrency = 1;
    if (source == 'llm') {
      concurrency = LLMSettings.normalizeConcurrency(
        prefs.getInt('llm_settings_concurrency'),
      );
    }

    final results = List<String>.filled(texts.length, '');
    int currentIndex = 0;

    Future<void> worker() async {
      while (true) {
        int index;
        if (currentIndex >= texts.length) return;
        index = currentIndex++;

        try {
          final translated = await translate(
            texts[index],
            sourceLang: sourceLang,
          );
          results[index] = translated;
        } catch (e) {
          _log.captureOutput('Translation batch item $index failed: $e');
          results[index] = texts[index];
        }
      }
    }

    final workers = List.generate(concurrency, (_) => worker());
    await Future.wait(workers);

    return results;
  }

  /// 分块翻译长文本
  /// 每块最多 1500 字符，避免超过翻译 API 的 URL 长度限制
  Future<String> translateLongText(
    String text, {
    String? sourceLang,
    Function(int current, int total)? onProgress,
  }) async {
    if (text.isEmpty) return text;

    // Google Translate 通过 URL 传参，URL 长度有限制
    // 考虑到 URL 编码后长度会增加，保守设置为 1500 字符
    const maxChunkSize = 1500;
    final chunks = <String>[];
    final lines = text.split('\n');

    String currentChunk = '';
    for (final line in lines) {
      // 预估加上换行符后的长度
      final estimatedLength = currentChunk.length + line.length + 1;

      if (estimatedLength > maxChunkSize && currentChunk.isNotEmpty) {
        // 当前块已满，保存并开始新块
        chunks.add(currentChunk);
        currentChunk = '';
      }

      // 如果单行就超过限制，按字符强制分割
      if (line.length > maxChunkSize) {
        if (currentChunk.isNotEmpty) {
          chunks.add(currentChunk);
          currentChunk = '';
        }

        for (int i = 0; i < line.length; i += maxChunkSize) {
          final endIndex = (i + maxChunkSize > line.length)
              ? line.length
              : i + maxChunkSize;
          chunks.add(line.substring(i, endIndex));
        }
      } else {
        // 正常情况，添加到当前块
        if (currentChunk.isNotEmpty) currentChunk += '\n';
        currentChunk += line;
      }
    }

    // 添加最后一块
    if (currentChunk.isNotEmpty) {
      chunks.add(currentChunk);
    }

    // 获取并发设置
    final prefs = await SharedPreferences.getInstance();
    final source = prefs.getString('translation_source') ?? 'google';
    int concurrency = 1;
    if (source == 'llm') {
      concurrency = LLMSettings.normalizeConcurrency(
        prefs.getInt('llm_settings_concurrency'),
      );
    }

    // 并发翻译
    final results = List<String>.filled(chunks.length, '');
    int currentIndex = 0;
    int completedCount = 0;

    Future<void> worker() async {
      while (true) {
        int index;
        if (currentIndex >= chunks.length) return;
        index = currentIndex++;

        try {
          final translated = await translate(
            chunks[index],
            sourceLang: sourceLang,
          );
          results[index] = translated;
        } catch (e) {
          _log.captureOutput('Translation chunk $index failed: $e');
          rethrow;
        } finally {
          completedCount++;
          onProgress?.call(completedCount, chunks.length);
        }
      }
    }

    final workers = List.generate(concurrency, (_) => worker());
    await Future.wait(workers);

    return results.join('\n');
  }

  /// 获取缓存的翻译
  Future<String?> _getCachedTranslation(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString(key);
      if (cached != null) {
        final data = json.decode(cached);
        // 缓存7天有效
        final timestamp = data['timestamp'] as int;
        if (DateTime.now().millisecondsSinceEpoch - timestamp <
            7 * 24 * 60 * 60 * 1000) {
          return data['translation'] as String;
        }
      }
    } catch (e) {
      _log.captureOutput('Cache read error: $e');
    }
    return null;
  }

  /// 缓存翻译结果
  Future<void> _cacheTranslation(String key, String translation) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final data = json.encode({
        'translation': translation,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });
      await prefs.setString(key, data);
    } catch (e) {
      _log.captureOutput('Cache write error: $e');
    }
  }

  /// 清除所有翻译缓存
  Future<void> clearCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys();
      for (final key in keys) {
        if (key.startsWith(_cachePrefix)) {
          await prefs.remove(key);
        }
      }
    } catch (e) {
      _log.captureOutput('Cache clear error: $e');
    }
  }

  /// 检测语言
  Future<String> detectLanguage(String text) async {
    try {
      final translation = await _googleTranslator.translate(text, from: 'auto');
      return translation.sourceLanguage.code;
    } catch (e) {
      _log.captureOutput('Language detection error: $e');
      return 'unknown';
    }
  }
}

class _TranslationLanguageConfig {
  const _TranslationLanguageConfig({
    required this.preferences,
    required this.allowCustomLanguage,
    required this.targetLocale,
  });

  final TranslationLanguagePreferences preferences;
  final bool allowCustomLanguage;
  final Locale targetLocale;

  String googleSourceLang(String? sourceLang) {
    return sourceLang ?? 'auto';
  }

  String? youdaoSourceLang(String? sourceLang) {
    return sourceLang;
  }

  String? microsoftSourceLang(String? sourceLang) {
    return sourceLang;
  }

  String cacheSourceLang(String? sourceLang) {
    return sourceLang ?? 'auto';
  }

  String cacheTargetLang() {
    if (allowCustomLanguage &&
        preferences.targetLanguage == TranslationTargetLanguage.custom &&
        preferences.customTargetLanguage.isNotEmpty) {
      return 'custom:${preferences.customTargetLanguage}';
    }
    return targetLocale.scriptCode != null
        ? '${targetLocale.languageCode}_${targetLocale.scriptCode}'
        : targetLocale.languageCode;
  }

  String? llmSourceLanguageName(String? sourceLang) {
    if (sourceLang != null && sourceLang != 'auto') {
      return _llmLanguageNameForCode(sourceLang);
    }
    return null;
  }

  String? llmTargetLanguageName() {
    if (allowCustomLanguage &&
        preferences.targetLanguage == TranslationTargetLanguage.custom &&
        preferences.customTargetLanguage.isNotEmpty) {
      return preferences.customTargetLanguage;
    }
    return null;
  }

  String _llmLanguageNameForCode(String code) {
    return switch (code.toLowerCase()) {
      'zh' ||
      'zh-cn' ||
      'zh-hans' ||
      'zh_chs' ||
      'zh-chs' => 'Simplified Chinese (zh-CN)',
      'zh-tw' ||
      'zh-hant' ||
      'zh_cht' ||
      'zh-cht' => 'Traditional Chinese (zh-TW)',
      'en' => 'English',
      'ja' => 'Japanese',
      'ru' => 'Russian',
      _ => code,
    };
  }
}
