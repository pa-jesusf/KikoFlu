import 'package:equatable/equatable.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/audio_track.dart';
import '../models/jasmr_work.dart';
import '../services/jasmr_api_service.dart';
import '../services/jasmr_database.dart';

final jasmrApiServiceProvider = Provider<JasmrApiService>((ref) {
  return JasmrApiService();
});

final jasmrDatabaseProvider = Provider<JasmrDatabase>((ref) {
  return JasmrDatabase.instance;
});

/// 本地收藏状态版本号；任何本地标记写入后自增，驱动卡片与详情刷新。
final jasmrLocalRevisionProvider = StateProvider<int>((ref) => 0);

final jasmrWorkStateProvider = FutureProvider.family<JasmrUserState?, String>((
  ref,
  workId,
) {
  ref.watch(jasmrLocalRevisionProvider);
  return ref.read(jasmrDatabaseProvider).getUserState(workId);
});

/// 把 Japanese ASMR 作品转换为现有播放器可直接播放的音轨。
AudioTrack buildJasmrAudioTrack(JasmrWork work) {
  final audioUrl = work.audioUrl;
  if (audioUrl == null || audioUrl.isEmpty) {
    throw StateError('Audio URL missing for ${work.id}');
  }
  return AudioTrack(
    id: 'jasmr:${work.id}',
    title: work.title,
    url: audioUrl,
    artist: work.artistLine.isEmpty ? null : work.artistLine,
    album: 'Japanese ASMR',
    artworkUrl: work.coverUrl,
    headers: JasmrApiService.mediaHeaders,
    source: 'jasmr',
    chapters: work.chapters
        .map(
          (chapter) =>
              AudioChapter(startMs: chapter.startMs, title: chapter.title),
        )
        .toList(growable: false),
  );
}

class JasmrBrowseState extends Equatable {
  final List<JasmrWork> works;
  final bool isLoading;
  final bool isLoadingMore;
  final String? error;
  final String? nextPageUrl;

  const JasmrBrowseState({
    this.works = const [],
    this.isLoading = false,
    this.isLoadingMore = false,
    this.error,
    this.nextPageUrl,
  });

  bool get hasMore => nextPageUrl != null && nextPageUrl!.isNotEmpty;

  @override
  List<Object?> get props => [
    works,
    isLoading,
    isLoadingMore,
    error,
    nextPageUrl,
  ];
}

class JasmrBrowseNotifier extends StateNotifier<JasmrBrowseState> {
  final JasmrApiService _api;
  final JasmrDatabase _db;
  int _generation = 0;

  JasmrBrowseNotifier(this._api, this._db) : super(const JasmrBrowseState());

  Future<void> refresh() async {
    final gen = ++_generation;
    state = JasmrBrowseState(works: state.works, isLoading: true);
    try {
      final page = await _api.fetchHome(page: 1);
      final merged = await _attachStatesAndCache(page.works);
      if (gen != _generation) return;
      state = JasmrBrowseState(works: merged, nextPageUrl: page.nextPageUrl);
    } catch (e) {
      if (gen != _generation) return;
      state = JasmrBrowseState(
        works: state.works,
        error: e.toString(),
        nextPageUrl: state.nextPageUrl,
      );
    }
  }

  Future<void> loadMore() async {
    if (state.isLoading || state.isLoadingMore || !state.hasMore) return;
    final gen = _generation;
    final currentNext = state.nextPageUrl;
    if (currentNext == null) return;

    state = JasmrBrowseState(
      works: state.works,
      isLoadingMore: true,
      nextPageUrl: currentNext,
    );
    try {
      final page = await _api.fetchPageUrl(currentNext);
      if (gen != _generation) return;
      final existingIds = state.works.map((w) => w.id).toSet();
      final newOnes = page.works
          .where((w) => !existingIds.contains(w.id))
          .toList();
      final mergedNew = await _attachStatesAndCache(newOnes);
      if (gen != _generation) return;
      state = JasmrBrowseState(
        works: [...state.works, ...mergedNew],
        nextPageUrl: page.nextPageUrl,
      );
    } catch (e) {
      if (gen != _generation) return;
      state = JasmrBrowseState(
        works: state.works,
        error: e.toString(),
        nextPageUrl: currentNext,
      );
    }
  }

  Future<List<JasmrWork>> _attachStatesAndCache(List<JasmrWork> works) async {
    if (works.isEmpty) return const [];
    for (final work in works) {
      try {
        await _db.upsertWork(work);
      } catch (_) {
        // 缓存失败不影响在线浏览。
      }
    }
    final states = await _db.getUserStates(works.map((w) => w.id).toList());
    return works.map((w) => w.withState(states[w.id])).toList();
  }
}

final jasmrBrowseProvider =
    StateNotifierProvider<JasmrBrowseNotifier, JasmrBrowseState>((ref) {
      return JasmrBrowseNotifier(
        ref.watch(jasmrApiServiceProvider),
        ref.watch(jasmrDatabaseProvider),
      );
    });

/// 详情页：优先返回已缓存的完整详情（含音频和章节），避免每次打开都等待
/// 站点响应；缓存不完整时再联网补全，离线时回退已有音频信息的缓存。
final jasmrDetailProvider = FutureProvider.family<JasmrWork, String>((
  ref,
  workId,
) async {
  final db = ref.read(jasmrDatabaseProvider);
  final api = ref.read(jasmrApiServiceProvider);
  final cached = await db.getWork(workId);
  if (cached == null) {
    throw StateError('找不到该作品，请先从列表页打开一次。');
  }

  if ((cached.audioUrl ?? '').isNotEmpty && cached.chapters.isNotEmpty) {
    return cached;
  }

  try {
    final detailed = await api.fetchWorkDetails(cached);
    await db.upsertWork(detailed);
    return await db.getWork(workId) ?? detailed;
  } catch (e) {
    if (cached.audioUrl != null && cached.audioUrl!.isNotEmpty) {
      return cached;
    }
    rethrow;
  }
});

class JasmrSearchState extends Equatable {
  final String query;
  final bool hasSearched;
  final List<JasmrWork> works;
  final bool isLoading;
  final bool isLoadingMore;
  final String? error;
  final String? nextPageUrl;

  const JasmrSearchState({
    this.query = '',
    this.hasSearched = false,
    this.works = const [],
    this.isLoading = false,
    this.isLoadingMore = false,
    this.error,
    this.nextPageUrl,
  });

  bool get hasMore => nextPageUrl != null && nextPageUrl!.isNotEmpty;

  @override
  List<Object?> get props => [
    query,
    hasSearched,
    works,
    isLoading,
    isLoadingMore,
    error,
    nextPageUrl,
  ];
}

class JasmrSearchNotifier extends StateNotifier<JasmrSearchState> {
  final JasmrApiService _api;
  final JasmrDatabase _db;
  int _generation = 0;

  JasmrSearchNotifier(this._api, this._db) : super(const JasmrSearchState());

  Future<void> search(String query) async {
    final keyword = query.trim();
    if (keyword.isEmpty) {
      clear();
      return;
    }

    final gen = ++_generation;
    state = JasmrSearchState(
      query: keyword,
      hasSearched: true,
      isLoading: true,
    );

    try {
      final page = await _api.search(keyword, page: 1);
      if (gen != _generation) return;
      final merged = await _attachStatesAndCache(page.works);
      if (gen != _generation) return;
      state = JasmrSearchState(
        query: keyword,
        hasSearched: true,
        works: merged,
        nextPageUrl: page.nextPageUrl,
      );
    } catch (e) {
      if (gen != _generation) return;
      state = JasmrSearchState(
        query: keyword,
        hasSearched: true,
        error: e.toString(),
      );
    }
  }

  Future<void> loadMore() async {
    if (state.isLoading || state.isLoadingMore || !state.hasMore) return;
    final gen = _generation;
    final currentNext = state.nextPageUrl;
    if (currentNext == null) return;

    state = JasmrSearchState(
      query: state.query,
      hasSearched: true,
      works: state.works,
      isLoadingMore: true,
      nextPageUrl: currentNext,
    );
    try {
      final page = await _api.fetchPageUrl(currentNext);
      if (gen != _generation) return;
      final existingIds = state.works.map((w) => w.id).toSet();
      final newOnes = page.works
          .where((w) => !existingIds.contains(w.id))
          .toList();
      final mergedNew = await _attachStatesAndCache(newOnes);
      if (gen != _generation) return;
      state = JasmrSearchState(
        query: state.query,
        hasSearched: true,
        works: [...state.works, ...mergedNew],
        nextPageUrl: page.nextPageUrl,
      );
    } catch (e) {
      if (gen != _generation) return;
      state = JasmrSearchState(
        query: state.query,
        hasSearched: true,
        works: state.works,
        error: e.toString(),
        nextPageUrl: currentNext,
      );
    }
  }

  void clear() {
    _generation++;
    state = const JasmrSearchState();
  }

  Future<List<JasmrWork>> _attachStatesAndCache(List<JasmrWork> works) async {
    if (works.isEmpty) return const [];
    for (final work in works) {
      try {
        await _db.upsertWork(work);
      } catch (_) {
        // 缓存失败不影响在线搜索。
      }
    }
    final states = await _db.getUserStates(works.map((w) => w.id).toList());
    return works.map((w) => w.withState(states[w.id])).toList();
  }
}

final jasmrSearchProvider =
    StateNotifierProvider<JasmrSearchNotifier, JasmrSearchState>((ref) {
      return JasmrSearchNotifier(
        ref.watch(jasmrApiServiceProvider),
        ref.watch(jasmrDatabaseProvider),
      );
    });

class JasmrLibraryState extends Equatable {
  static const Object _keep = Object();

  final List<JasmrWork> works;
  final List<String> categories;
  final bool isLoading;
  final String? error;
  final String? progressFilter;
  final String? categoryFilter;
  final int minRating;
  final String keyword;

  const JasmrLibraryState({
    this.works = const [],
    this.categories = const [],
    this.isLoading = false,
    this.error,
    this.progressFilter,
    this.categoryFilter,
    this.minRating = 0,
    this.keyword = '',
  });

  JasmrLibraryState copyWith({
    List<JasmrWork>? works,
    List<String>? categories,
    bool? isLoading,
    Object? error = _keep,
    Object? progressFilter = _keep,
    Object? categoryFilter = _keep,
    int? minRating,
    String? keyword,
  }) {
    return JasmrLibraryState(
      works: works ?? this.works,
      categories: categories ?? this.categories,
      isLoading: isLoading ?? this.isLoading,
      error: error == _keep ? this.error : error as String?,
      progressFilter: progressFilter == _keep
          ? this.progressFilter
          : progressFilter as String?,
      categoryFilter: categoryFilter == _keep
          ? this.categoryFilter
          : categoryFilter as String?,
      minRating: minRating ?? this.minRating,
      keyword: keyword ?? this.keyword,
    );
  }

  @override
  List<Object?> get props => [
    works,
    categories,
    isLoading,
    error,
    progressFilter,
    categoryFilter,
    minRating,
    keyword,
  ];
}

class JasmrLibraryNotifier extends StateNotifier<JasmrLibraryState> {
  final JasmrDatabase _db;

  JasmrLibraryNotifier(this._db) : super(const JasmrLibraryState());

  Future<void> load() async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      final works = await _db.getLibraryWorks(
        progressFilter: state.progressFilter,
        categoryFilter: state.categoryFilter,
        minRating: state.minRating,
        keyword: state.keyword,
      );
      final categories = await _db.getCategories();
      if (!mounted) return;
      state = state.copyWith(
        works: works,
        categories: categories,
        isLoading: false,
        error: null,
      );
    } catch (e) {
      if (!mounted) return;
      state = state.copyWith(isLoading: false, error: e.toString());
    }
  }

  Future<void> setProgressFilter(String? value) async {
    state = state.copyWith(progressFilter: value);
    await load();
  }

  Future<void> setCategoryFilter(String? value) async {
    state = state.copyWith(categoryFilter: value);
    await load();
  }

  Future<void> setMinRating(int value) async {
    state = state.copyWith(minRating: value);
    await load();
  }

  Future<void> setKeyword(String value) async {
    state = state.copyWith(keyword: value);
    await load();
  }
}

final jasmrLibraryProvider =
    StateNotifierProvider<JasmrLibraryNotifier, JasmrLibraryState>((ref) {
      return JasmrLibraryNotifier(ref.watch(jasmrDatabaseProvider));
    });
