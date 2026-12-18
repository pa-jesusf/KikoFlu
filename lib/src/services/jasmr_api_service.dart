import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../models/jasmr_work.dart';
import 'jasmr_session.dart';
import 'jasmr_web_bridge.dart';

class JasmrApiException implements Exception {
  final String message;
  final int? statusCode;

  const JasmrApiException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

class JasmrPage {
  final List<JasmrWork> works;
  final String? nextPageUrl;

  const JasmrPage({required this.works, this.nextPageUrl});
}

/// Japanese ASMR（japaneseasmr.com）网页数据源。
///
/// 站点没有公开 JSON API，这里解析其 WordPress 列表页、搜索页和作品页，
/// 并把页面中的音频地址、时间戳章节和作品信息整理成 App 内部模型。
class JasmrApiService {
  static const String baseUrl = 'https://japaneseasmr.com';
  static const String siteReferer = 'https://japaneseasmr.com/';
  static const String browserUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36';

  /// 站点的音频与封面 CDN 会校验 Referer，播放和图片请求都要带上。
  ///
  /// `Accept-Encoding: identity` 必须保留：just_audio 在带 headers 时会走本地
  /// HTTP 代理，而该代理会把 Dart 已自动解压的响应连同 `Content-Encoding: gzip`
  /// 一起转发给播放器，导致 m3u8 被播放器当成损坏的 gzip 数据而报格式错误。
  static const Map<String, String> mediaHeaders = {
    'Referer': siteReferer,
    'User-Agent': browserUserAgent,
    'Accept': '*/*',
    'Accept-Encoding': 'identity',
  };

  static const List<String> mediaHostSuffixes = ['weeab0o.xyz', 'weeabo0.xyz'];

  final Dio _dio;

  JasmrApiService({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: const Duration(seconds: 30),
              sendTimeout: const Duration(seconds: 20),
              responseType: ResponseType.plain,
              followRedirects: true,
              validateStatus: (status) => status != null && status < 500,
              headers: {
                'User-Agent': browserUserAgent,
                'Referer': siteReferer,
                'Accept':
                    'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
                'Accept-Language': 'en-US,en;q=0.9,ja;q=0.8,zh-CN;q=0.7',
              },
            ),
          );

  static bool needsMediaHeaders(String? url) {
    if (url == null || url.isEmpty) return false;
    final host = Uri.tryParse(url)?.host ?? '';
    return mediaHostSuffixes.any((suffix) => host.endsWith(suffix));
  }

  /// 首页 / 最新更新列表。
  Future<JasmrPage> fetchHome({int page = 1}) {
    final url = page <= 1 ? '$baseUrl/' : '$baseUrl/page/$page/';
    return fetchPageUrl(url);
  }

  /// 关键词搜索。站点搜索路由为 `/search/{keyword}/`；若被拦截则回退到 `?s=`。
  Future<JasmrPage> search(String query, {int page = 1}) async {
    final keyword = query.trim();
    if (keyword.isEmpty) return const JasmrPage(works: []);

    final encoded = Uri.encodeComponent(keyword);
    final path = page <= 1
        ? '$baseUrl/search/$encoded/'
        : '$baseUrl/search/$encoded/page/$page/';

    try {
      final result = await fetchPageUrl(path);
      if (result.works.isNotEmpty || page > 1) return result;
    } on JasmrApiException {
      // 回退到 WordPress 原生查询参数。
    }

    final fallback = page <= 1
        ? '$baseUrl/?s=$encoded'
        : '$baseUrl/page/$page/?s=$encoded';
    return fetchPageUrl(fallback);
  }

  /// 判断响应体是否是 Cloudflare 的人机验证/挑战页。
  static bool _isChallengeBody(String body) {
    // 注意：正常页面也会引用 Cloudflare 的 challenge-platform 脚本，
    // 不能用它判断挑战页，必须看挑战页特有的标题/标记。
    final lower = body.toLowerCase();
    return lower.contains('<title>just a moment') ||
        lower.contains('<title>attention required! | cloudflare') ||
        body.contains('cf-browser-verification') ||
        body.contains('cf-challenge-running') ||
        lower.contains('checking if the site connection is secure');
  }

  static const String challengeRequiredMessage =
      'Japanese ASMR 需要先通过站点人机验证（Cloudflare）。'
      '请到「设置 → Japanese ASMR 站点验证」完成一次验证后再试。';

  /// 抓取一个列表页（首页、搜索页或分页链接）。
  Future<JasmrPage> fetchPageUrl(String url) async {
    final body = await _getHtml(url);
    if (_isChallengeBody(body)) {
      throw const JasmrApiException(challengeRequiredMessage, statusCode: 403);
    }
    return _parseListing(body);
  }

  /// 抓取作品详情页，解析标题、声优、社团、标签、音频地址和章节。
  Future<JasmrWork> fetchWorkDetails(JasmrWork work) async {
    final pageUrl = work.pageUrl;
    if (pageUrl == null || pageUrl.isEmpty) return work;

    final body = await _getHtml(pageUrl);
    if (_isChallengeBody(body)) {
      throw const JasmrApiException(challengeRequiredMessage, statusCode: 403);
    }
    final doc = html_parser.parse(body);

    final h1Title = _cleanText(doc.querySelector('h1.page-title')?.text);
    final rawTitleBlock = _cleanText(doc.querySelector('#work_title_jp')?.text);

    final title = h1Title.isNotEmpty
        ? h1Title
        : (rawTitleBlock.isNotEmpty ? rawTitleBlock : work.title);

    final rjMatch = RegExp(
      r'RJ\s*Code\s*[:：]\s*([A-Za-z]{2}\d{5,})',
      caseSensitive: false,
    ).firstMatch(body);
    final rjFromTitle = RegExp(
      r'\b(RJ|RE|VJ|BJ)\d{5,}\b',
      caseSensitive: false,
    ).firstMatch('${work.id} $title $rawTitleBlock');
    final rjCode =
        (rjMatch?.group(1) ??
                (work.id.toUpperCase().startsWith('POST_')
                    ? rjFromTitle?.group(0)
                    : work.id))
            ?.toUpperCase();

    final cvText = _stripCvPrefix(
      _cleanText(doc.querySelector('#voice_actors')?.text),
    );
    final cv = cvText.isNotEmpty ? cvText : work.cv;

    final coverFromPage = _firstNonEmpty([
      doc.querySelector('a#img_cover')?.attributes['href'],
      doc.querySelector('video[poster]')?.attributes['poster'],
      _imgSource(doc.querySelector('#img_cover_thumbnail img')),
      _imgSource(doc.querySelector('.fotorama a img')),
    ]);

    final audioFromPage = _firstNonEmpty([
      doc.querySelector('video source[src]')?.attributes['src'],
      doc.querySelector('video[src]')?.attributes['src'],
      doc.querySelector('audio[src]')?.attributes['src'],
      doc.querySelector('audio source[src]')?.attributes['src'],
    ]);
    var audioUrl = audioFromPage;
    if (audioUrl == null && rjCode != null && rjCode.isNotEmpty) {
      audioUrl = await _resolveFallbackAudio(rjCode);
    }

    final chapters = _parseChapters(doc);
    final meta = _parseCommentMetadata(body);
    final categoriesFromPage = doc
        .querySelectorAll('.entry-tagline .post-meta-span-category a')
        .map((e) => _cleanText(e.text))
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    final categories = categoriesFromPage.isNotEmpty
        ? categoriesFromPage
        : work.categories;

    final circle =
        _firstNonEmpty([meta.circle, work.circle]) ??
        _circleFromCategories(categories);

    final releaseDate = _firstNonEmpty([work.releaseDate, meta.releaseDate]);
    final ageRating = _firstNonEmpty([meta.ageRating, work.ageRating]);
    final tags = meta.tags.isNotEmpty ? meta.tags : work.tags;

    var description = _cleanText(
      doc.querySelector('meta[name="description"]')?.attributes['content'],
    );
    if (description.length > 1200) {
      description = '${description.substring(0, 1200)}…';
    }

    return work.copyWith(
      title: title,
      circle: circle,
      cv: cv,
      coverUrl: coverFromPage ?? work.coverUrl,
      audioUrl: audioUrl,
      releaseDate: releaseDate,
      ageRating: ageRating,
      tags: tags,
      categories: categories,
      synopsis: description.isNotEmpty ? description : work.synopsis,
      chapters: chapters.isNotEmpty ? chapters : work.chapters,
    );
  }

  String? _normalizeDate(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final match = RegExp(r'^(\d{4}-\d{2}-\d{2})').firstMatch(trimmed);
    return match?.group(1) ?? trimmed;
  }

  /// 抓取站点页面的 HTML。
  ///
  /// 首选应用内 WebView 桥（浏览器内 fetch，自带 Cloudflare 会话），
  /// 桥不可用或请求异常时回退到 Dio（带本地保存的 Cookie / UA）。
  Future<String> _getHtml(String url) async {
    await JasmrSession.ensureLoaded();
    try {
      final page = await JasmrWebBridge.instance.fetch(url);
      if (page.status == 403 ||
          page.status == 503 ||
          _isChallengeBody(page.body)) {
        // 隐藏 WebView 可能已经停在挑战页上，重置掉，等用户重新验证后重建。
        await JasmrWebBridge.instance.reset();
        throw JasmrApiException(
          challengeRequiredMessage,
          statusCode: page.status == 0 ? 403 : page.status,
        );
      }
      if (page.status < 200 || page.status >= 400) {
        throw JasmrApiException(
          'Japanese ASMR 站点请求失败（HTTP ${page.status}）',
          statusCode: page.status,
        );
      }
      if (page.body.trim().isNotEmpty) return page.body;
    } on JasmrApiException {
      rethrow;
    } catch (_) {
      // WebView 桥不可用（例如缺少 WebView2 运行时）时走下面的 HTTP 回退。
    }

    final response = await _dio.get<String>(
      url,
      options: Options(
        headers: JasmrSession.siteHeaders.isEmpty
            ? null
            : Map<String, dynamic>.from(JasmrSession.siteHeaders),
      ),
    );
    final status = response.statusCode ?? 0;
    final body = _bodyAsString(response.data);
    if (status == 403 || status == 503 || _isChallengeBody(body)) {
      throw JasmrApiException(challengeRequiredMessage, statusCode: status);
    }
    if (status < 200 || status >= 400) {
      throw JasmrApiException(
        'Japanese ASMR 站点请求失败（HTTP $status）',
        statusCode: status,
      );
    }
    return body;
  }

  /// 封面图等媒体请求的请求头：站内图片带上 Cloudflare 会话 Cookie。
  static Map<String, String> headersForUrl(String? url) {
    if (!JasmrSession.isSiteHost(url)) return mediaHeaders;
    final headers = Map<String, String>.from(mediaHeaders);
    final cookie = JasmrSession.siteHeaders['Cookie'];
    if (cookie != null && cookie.isNotEmpty) {
      headers['Cookie'] = cookie;
    }
    final ua = JasmrSession.siteHeaders['User-Agent'];
    if (ua != null && ua.isNotEmpty) {
      headers['User-Agent'] = ua;
    }
    return headers;
  }

  String _bodyAsString(dynamic data) {
    if (data is String) return data;
    if (data is List<int>) return utf8.decode(data, allowMalformed: true);
    return data?.toString() ?? '';
  }

  JasmrPage _parseListing(String html) {
    final doc = html_parser.parse(html);
    final works = <JasmrWork>[];

    for (final li in doc.querySelectorAll('li.site-archive-post')) {
      final work = _parseListingItem(li);
      if (work != null) works.add(work);
    }

    final nextLink =
        doc.querySelector('a.next.page-numbers') ??
        doc.querySelector('a[rel="next"]');
    final nextHref = nextLink?.attributes['href'];
    final nextPageUrl = (nextHref != null && nextHref.isNotEmpty)
        ? _absoluteUrl(nextHref)
        : null;

    return JasmrPage(works: works, nextPageUrl: nextPageUrl);
  }

  JasmrWork? _parseListingItem(dom.Element li) {
    final link =
        li.querySelector('h2.entry-title a') ??
        li.querySelector('.entry-title a');
    if (link == null) return null;

    final rawHref = link.attributes['href'];
    if (rawHref == null || rawHref.isEmpty) return null;

    final pageUrl = _absoluteUrl(rawHref);
    final title = _cleanText(link.text);
    if (title.isEmpty) return null;

    final postId = _postIdFromUrl(pageUrl);
    final date = _normalizeDate(
      li.querySelector('time')?.attributes['datetime'],
    );

    final img = li.querySelector('img');
    final coverUrl = _imgSource(img);

    final categories = li
        .querySelectorAll('.post-meta-span-category a')
        .map((e) => _cleanText(e.text))
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    // 列表页摘要节点的文本经常为空（内容嵌套在子 div 中），直接取整条列表文本。
    final excerpt = _cleanText(li.text);
    final rjRegex = RegExp(r'\b(RJ|RE|VJ|BJ)\d{5,}\b', caseSensitive: false);
    final rjMatch = rjRegex.firstMatch('$title $excerpt');
    final rjCode = rjMatch?.group(0)?.toUpperCase();

    final cvMatch = RegExp(
      r'CV\s*[:：]\s*(.+?)(?:\s+(?:RJ\s*Code|Release\s*Date)\s*[:：].*)?$',
      caseSensitive: false,
    ).firstMatch(excerpt);
    final cv = cvMatch?.group(1)?.trim();

    final circleMatch = RegExp(r'\[\d{6}\]\[([^\]]+)\]').firstMatch(excerpt);
    final circle =
        circleMatch?.group(1)?.trim() ?? _circleFromCategories(categories);

    final id = rjCode ?? (postId != null ? 'post_$postId' : pageUrl);

    return JasmrWork(
      id: id,
      postId: postId,
      title: title,
      circle: circle,
      cv: cv,
      coverUrl: coverUrl,
      pageUrl: pageUrl,
      releaseDate: date,
      categories: categories,
      tags: const [],
      chapters: const [],
    );
  }

  List<JasmrChapter> _parseChapters(dom.Document doc) {
    final tables = <dom.Element>[];
    final primary = doc.querySelector('#plyr-chapter-playlist');
    if (primary != null) tables.add(primary);
    if (tables.isEmpty) {
      final basic = doc.querySelector('#basic-chapter-playlist');
      if (basic != null) tables.add(basic);
    }
    if (tables.isEmpty) {
      for (final table in doc.querySelectorAll('table')) {
        if (table.querySelector('td.start_time') != null) {
          tables.add(table);
        }
      }
    }

    for (final table in tables) {
      final byStart = <int, String>{};
      for (final row in table.querySelectorAll('tr')) {
        final timeCell = row.querySelector('td.start_time');
        final titleCell = row.querySelector('td.chapter_title');
        if (timeCell == null || titleCell == null) continue;

        final timeLink = timeCell.querySelector('a');
        int? startMs;
        final dataValue = timeLink?.attributes['data-value'];
        if (dataValue != null) {
          final seconds = int.tryParse(dataValue.trim());
          if (seconds != null && seconds >= 0) {
            startMs = seconds * 1000;
          }
        }
        startMs ??= _parseTimecode(timeCell.text);
        if (startMs == null) continue;

        final titleLink = titleCell.querySelector('a');
        final title = _cleanText(
          titleLink?.attributes['data-track-title'] ??
              titleLink?.text ??
              titleCell.text,
        );
        if (title.isEmpty) continue;

        byStart.putIfAbsent(startMs, () => title);
      }

      if (byStart.isNotEmpty) {
        final chapters =
            byStart.entries
                .map(
                  (entry) =>
                      JasmrChapter(startMs: entry.key, title: entry.value),
                )
                .toList()
              ..sort((a, b) => a.startMs.compareTo(b.startMs));
        return chapters;
      }
    }
    return const [];
  }

  _CommentMetadata _parseCommentMetadata(String html) {
    final blockMatch = RegExp(
      r'<!--\s*\[eng rjcode[\s\S]*?-->',
    ).firstMatch(html);
    final block = blockMatch?.group(0) ?? '';

    String? pick(String pattern) {
      final match = RegExp(pattern, caseSensitive: false).firstMatch(block);
      final value = match?.group(1)?.trim();
      return (value == null || value.isEmpty) ? null : value;
    }

    final releaseDate = pick(r'RELEASE DATE\s*=\s*(.*?)\s+CIRCLE ID');
    final circle = pick(r'JP CIRCLE\s*=\s*(.*?)\s+ENG SERIES');
    final ageRating = pick(r'AGE RATING\s*=\s*(.*?)\s+Comments');
    final rawTags =
        pick(r'DLSITE EN TAGS\s*=\s*(.*?)\s+DLSITE JP TAGS') ??
        pick(r'TAGS\s*=\s*(.*?)\s+DLSITE EN TAGS');

    final tags = <String>[];
    if (rawTags != null) {
      for (final tag in rawTags.split(RegExp(r'[,，、]'))) {
        final trimmed = tag.trim();
        if (trimmed.isNotEmpty && !tags.contains(trimmed)) {
          tags.add(trimmed);
        }
      }
    }

    return _CommentMetadata(
      releaseDate: releaseDate,
      circle: circle,
      ageRating: ageRating,
      tags: tags,
    );
  }

  Future<String?> _resolveFallbackAudio(String rjCode) async {
    for (final ext in const ['m3u8', 'mp3']) {
      final candidate = 'https://v.weeab0o.xyz/$rjCode.$ext';
      try {
        final response = await _dio.head<String>(
          candidate,
          options: Options(
            headers: mediaHeaders,
            responseType: ResponseType.plain,
            validateStatus: (_) => true,
          ),
        );
        final status = response.statusCode ?? 0;
        if (status >= 200 && status < 400) {
          return candidate;
        }
      } catch (_) {
        // 尝试下一个候选地址。
      }
    }
    return null;
  }

  String? _imgSource(dom.Element? img) {
    if (img == null) return null;
    final lazy = img.attributes['data-src'];
    if (lazy != null && lazy.startsWith('http')) return lazy;
    final src = img.attributes['src'];
    if (src != null && src.startsWith('http')) return src;
    return null;
  }

  String _absoluteUrl(String input) {
    final trimmed = input.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme) return trimmed;
    return Uri.parse('$baseUrl/').resolve(trimmed).toString();
  }

  int? _postIdFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    for (final segment in uri.pathSegments.reversed) {
      if (segment.isEmpty) continue;
      final id = int.tryParse(segment);
      if (id != null) return id;
      break;
    }
    return null;
  }

  int? _parseTimecode(String raw) {
    final value = raw.trim();
    final match = RegExp(r'(\d+):(\d{1,2}):(\d{1,2})').firstMatch(value);
    if (match != null) {
      final hours = int.parse(match.group(1)!);
      final minutes = int.parse(match.group(2)!);
      final seconds = int.parse(match.group(3)!);
      return ((hours * 3600) + (minutes * 60) + seconds) * 1000;
    }
    final shortMatch = RegExp(r'^(\d{1,2}):(\d{1,2})$').firstMatch(value);
    if (shortMatch != null) {
      final minutes = int.parse(shortMatch.group(1)!);
      final seconds = int.parse(shortMatch.group(2)!);
      return ((minutes * 60) + seconds) * 1000;
    }
    return null;
  }

  String _stripCvPrefix(String input) {
    return input
        .replaceFirst(RegExp(r'^\s*CV\s*[:：]\s*', caseSensitive: false), '')
        .trim();
  }

  String? _circleFromCategories(List<String> categories) {
    for (final category in categories) {
      final lower = category.toLowerCase();
      if (lower == 'nsfw' || lower == 'requested') continue;
      if (lower.startsWith('rating')) continue;
      return category;
    }
    return null;
  }

  String _cleanText(String? input) {
    if (input == null) return '';
    return input.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  String? _firstNonEmpty(List<String?> candidates) {
    for (final candidate in candidates) {
      if (candidate != null) {
        final trimmed = candidate.trim();
        if (trimmed.isNotEmpty) return trimmed;
      }
    }
    return null;
  }
}

class _CommentMetadata {
  final String? releaseDate;
  final String? circle;
  final String? ageRating;
  final List<String> tags;

  const _CommentMetadata({
    this.releaseDate,
    this.circle,
    this.ageRating,
    this.tags = const [],
  });
}
