import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../models/jasmr_work.dart';
import '../models/work.dart';
import '../providers/auth_provider.dart';
import '../providers/jasmr_providers.dart';
import '../services/jasmr_api_service.dart';
import '../utils/work_cover_prefetch.dart';
import 'jasmr_work_detail_screen.dart';
import 'work_detail_screen.dart';

/// 一次搜索同时查询 ASMR.one 与 Japanese ASMR，并把结果合并成同一个列表。
///
/// 合并规则：优先按 RJ 编号配对，其次按规范化标题配对。同一部作品在两个站点
/// 都出现时只显示一张卡片，卡片上会同时挂两个来源标识；点开时优先进入
/// ASMR.one 的详情页（信息更全），只有 Japanese ASMR 收录的作品进入本地详情页。
class UnifiedSearchScreen extends ConsumerStatefulWidget {
  /// 传给 ASMR.one 的关键词（可能包含 `$rate:4$` 之类的筛选语法）。
  final String keyword;

  /// 纯文本关键词，用于 Japanese ASMR 站内搜索。
  final String textQuery;

  const UnifiedSearchScreen({
    super.key,
    required this.keyword,
    required this.textQuery,
  });

  @override
  ConsumerState<UnifiedSearchScreen> createState() =>
      _UnifiedSearchScreenState();
}

class _UnifiedSearchScreenState extends ConsumerState<UnifiedSearchScreen> {
  final List<_UnifiedHit> _hits = [];
  bool _loading = false;
  bool _loadingMore = false;
  String? _asmrError;
  String? _jasmrError;
  int _asmrPage = 0;
  int _jasmrPage = 0;
  bool _asmrHasMore = true;
  bool _jasmrHasMore = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadFirstPage());
  }

  String get _jasmrQuery {
    final text = widget.textQuery.trim();
    return text.isEmpty ? widget.keyword.trim() : text;
  }

  Future<void> _loadFirstPage() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _hits.clear();
      _asmrError = null;
      _jasmrError = null;
      _asmrPage = 0;
      _jasmrPage = 0;
      _asmrHasMore = true;
      _jasmrHasMore = true;
    });
    await Future.wait([_loadAsmrPage(), _loadJasmrPage()]);
    if (!mounted) return;
    _interleave();
    setState(() => _loading = false);
  }

  Future<void> _loadMore() async {
    if (_loadingMore) return;
    setState(() => _loadingMore = true);
    await Future.wait([
      if (_asmrHasMore) _loadAsmrPage(),
      if (_jasmrHasMore) _loadJasmrPage(),
    ]);
    if (!mounted) return;
    _interleave();
    setState(() => _loadingMore = false);
  }

  Future<void> _loadAsmrPage() async {
    final api = ref.read(kikoeruApiServiceProvider);
    final auth = ref.read(authProvider);
    if ((auth.host ?? '').isEmpty || (auth.token ?? '').isEmpty) {
      // 未登录时跳过 ASMR.one，只显示 Japanese ASMR 的结果。
      _asmrHasMore = false;
      return;
    }
    try {
      final result = await api.searchWorks(
        keyword: widget.keyword,
        page: _asmrPage + 1,
        pageSize: 20,
      );
      final works = (result['works'] as List)
          .map((json) => Work.fromJson(json as Map<String, dynamic>))
          .toList();
      final pagination = result['pagination'] as Map<String, dynamic>?;
      final total = (pagination?['totalCount'] as num?)?.toInt();
      _asmrPage += 1;
      _asmrHasMore = works.isNotEmpty && (total == null || _asmrPage * 20 < total);
      _addAsmr(works);
      _asmrError = null;
    } catch (e) {
      _asmrError = e.toString();
      _asmrHasMore = false;
    }
  }

  Future<void> _loadJasmrPage() async {
    final query = _jasmrQuery;
    if (query.isEmpty) {
      _jasmrHasMore = false;
      return;
    }
    try {
      final page = await ref
          .read(jasmrApiServiceProvider)
          .search(query, page: _jasmrPage + 1);
      _jasmrPage += 1;
      _jasmrHasMore = page.works.isNotEmpty && page.nextPageUrl != null;
      _addJasmr(page.works);
      _jasmrError = null;
    } catch (e) {
      _jasmrError = e.toString();
      _jasmrHasMore = false;
    }
  }

  void _addAsmr(List<Work> works) {
    for (final work in works) {
      final hit = _findMatch(
        rj: _rjOf(work.sourceId ?? work.title),
        title: work.title,
      );
      if (hit == null) {
        _hits.add(_UnifiedHit(work: work));
      } else {
        hit.work ??= work;
      }
    }
  }

  void _addJasmr(List<JasmrWork> works) {
    for (final work in works) {
      final hit = _findMatch(rj: _rjOf(work.id) ?? _rjOf(work.title), title: work.title);
      if (hit == null) {
        _hits.add(_UnifiedHit(jasmr: work));
      } else {
        hit.jasmr ??= work;
      }
    }
  }

  _UnifiedHit? _findMatch({String? rj, required String title}) {
    final normalized = _normalizeTitle(title);
    for (final hit in _hits) {
      if (rj != null &&
          hit.rjCode != null &&
          hit.rjCode!.toUpperCase() == rj.toUpperCase()) {
        return hit;
      }
    }
    if (normalized.isEmpty) return null;
    for (final hit in _hits) {
      if (_normalizeTitle(hit.title) == normalized) return hit;
    }
    return null;
  }

  /// 让两个来源的结果在列表中交替出现，避免一屏全是同一个站点。
  void _interleave() {
    if (_hits.length < 3) return;
    final asmrOnly = _hits.where((h) => h.jasmr == null).toList();
    final jasmrOnly = _hits.where((h) => h.work == null).toList();
    final both = _hits.where((h) => h.work != null && h.jasmr != null).toList();
    if (asmrOnly.isEmpty || jasmrOnly.isEmpty) return;
    final merged = <_UnifiedHit>[...both];
    var i = 0;
    while (i < asmrOnly.length || i < jasmrOnly.length) {
      if (i < asmrOnly.length) merged.add(asmrOnly[i]);
      if (i < jasmrOnly.length) merged.add(jasmrOnly[i]);
      i++;
    }
    _hits
      ..clear()
      ..addAll(merged);
  }

  static String? _rjOf(String? raw) {
    if (raw == null) return null;
    final match = RegExp(r'(RJ|BJ|VJ)\d{6,}', caseSensitive: false).firstMatch(raw);
    return match?.group(0)?.toUpperCase();
  }

  static String _normalizeTitle(String raw) => raw
      .toLowerCase()
      .replaceAll(RegExp(r'\[[^\]]*\]'), '')
      .replaceAll(RegExp(r'[^0-9a-z\u3040-\u30ff\u4e00-\u9fff]+'), '');

  bool get _hasMore => _asmrHasMore || _jasmrHasMore;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _jasmrQuery.isEmpty ? widget.keyword : _jasmrQuery,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: s.refresh,
            icon: const Icon(Icons.refresh),
            onPressed: _loadFirstPage,
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _loadFirstPage,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (_asmrError != null || _jasmrError != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_asmrError != null)
                        _SourceErrorBanner(
                          label: s.sourceAsmrOne,
                          message: _asmrError!,
                        ),
                      if (_jasmrError != null)
                        _SourceErrorBanner(
                          label: s.sourceJapaneseAsmr,
                          message: _jasmrError!,
                        ),
                    ],
                  ),
                ),
              ),
            if (_loading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_hits.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Text(
                    s.noResults,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.all(12),
                sliver: SliverGrid(
                  gridDelegate:
                      const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 180,
                        mainAxisSpacing: 12,
                        crossAxisSpacing: 12,
                        childAspectRatio: 0.58,
                      ),
                  delegate: SliverChildBuilderDelegate((context, index) {
                    return _UnifiedWorkCard(
                      hit: _hits[index],
                      onTap: () => _openDetail(_hits[index]),
                    );
                  }, childCount: _hits.length),
                ),
              ),
            if (!_loading && _hits.isNotEmpty && _hasMore)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  child: Center(
                    child: _loadingMore
                        ? const Padding(
                            padding: EdgeInsets.all(8),
                            child: SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : OutlinedButton.icon(
                            onPressed: _loadMore,
                            icon: const Icon(Icons.expand_more),
                            label: Text(s.jasmrLoadMore),
                          ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _openDetail(_UnifiedHit hit) {
    if (hit.work != null) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => WorkDetailScreen(work: hit.work!),
        ),
      );
      return;
    }
    final jasmr = hit.jasmr;
    if (jasmr == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => JasmrWorkDetailScreen(
          workId: jasmr.id,
          initialWork: jasmr,
        ),
      ),
    );
  }
}

class _UnifiedHit {
  Work? work;
  JasmrWork? jasmr;

  _UnifiedHit({this.work, this.jasmr});

  bool get hasAsmr => work != null;
  bool get hasJasmr => jasmr != null;

  String get title => work?.title ?? jasmr?.title ?? '';

  String? get rjCode =>
      _UnifiedSearchScreenState._rjOf(work?.sourceId ?? work?.title) ??
      _UnifiedSearchScreenState._rjOf(jasmr?.id) ??
      _UnifiedSearchScreenState._rjOf(jasmr?.title);

  String? get circle => work?.name ?? jasmr?.circle;

  String? get cast {
    final vas = work?.vas;
    if (vas != null && vas.isNotEmpty) {
      return vas.map((va) => va.name).whereType<String>().join('、');
    }
    return jasmr?.cv;
  }
}

class _UnifiedWorkCard extends ConsumerWidget {
  final _UnifiedHit hit;
  final VoidCallback onTap;

  const _UnifiedWorkCard({required this.hit, required this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final auth = ref.watch(authProvider);

    Widget cover;
    if (hit.work != null && (auth.host ?? '').isNotEmpty) {
      cover = Image(
        image: createWorkCoverImageProvider(
          work: hit.work!,
          host: auth.host ?? '',
          token: auth.token ?? '',
        ),
        fit: BoxFit.cover,
        errorBuilder: (context, error, stack) => _coverFallback(theme),
      );
    } else if ((hit.jasmr?.coverUrl ?? '').isNotEmpty) {
      cover = CachedNetworkImage(
        imageUrl: hit.jasmr!.coverUrl!,
        httpHeaders: JasmrApiService.headersForUrl(hit.jasmr!.coverUrl),
        fit: BoxFit.cover,
        errorWidget: (context, url, error) => _coverFallback(theme),
      );
    } else {
      cover = _coverFallback(theme);
    }

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  cover,
                  Positioned(
                    left: 6,
                    top: 6,
                    child: Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        if (hit.hasAsmr) _SourcePill(label: s.sourceAsmrOne),
                        if (hit.hasJasmr) _SourcePill(label: s.sourceJapaneseAsmr),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            hit.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w600,
              height: 1.25,
            ),
          ),
          if ((hit.cast ?? '').isNotEmpty || (hit.circle ?? '').isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                [hit.circle, hit.cast].whereType<String>().where((e) => e.isNotEmpty).join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _coverFallback(ThemeData theme) => Container(
    color: theme.colorScheme.surfaceContainerHighest,
    child: Icon(Icons.audiotrack, color: theme.colorScheme.onSurfaceVariant),
  );
}

class _SourcePill extends StatelessWidget {
  final String label;

  const _SourcePill({required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onPrimary,
          fontSize: 9,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _SourceErrorBanner extends StatelessWidget {
  final String label;
  final String message;

  const _SourceErrorBanner({required this.label, required this.message});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.errorContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$label: $message',
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onErrorContainer,
        ),
      ),
    );
  }
}