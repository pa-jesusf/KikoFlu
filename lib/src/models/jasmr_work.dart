import 'dart:convert';
import 'package:equatable/equatable.dart';

/// Japanese ASMR 作品里的一个时间戳章节。
class JasmrChapter extends Equatable {
  final int startMs;
  final String title;

  const JasmrChapter({required this.startMs, required this.title});

  factory JasmrChapter.fromJson(Map<String, dynamic> json) => JasmrChapter(
    startMs: (json['startMs'] as num?)?.toInt() ?? 0,
    title: json['title'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {'startMs': startMs, 'title': title};

  factory JasmrChapter.fromMap(Map<String, Object?> map) => JasmrChapter(
    startMs: (map['start_ms'] as num?)?.toInt() ?? 0,
    title: map['title'] as String? ?? '',
  );

  Map<String, Object?> toMap({required String workId, required int index}) => {
    'work_id': workId,
    'chapter_index': index,
    'title': title,
    'start_ms': startMs,
  };

  @override
  List<Object?> get props => [startMs, title];
}

/// 本地保存的 Japanese ASMR 收藏/评分/分类与播放记录。
class JasmrUserState extends Equatable {
  final String workId;

  /// 收藏状态：marked / listening / listened / replay / postponed
  final String? progress;
  final int? rating;
  final String? category;
  final int positionMs;
  final int durationMs;
  final int playCount;
  final String? lastPlayedAt;
  final String? updatedAt;

  const JasmrUserState({
    required this.workId,
    this.progress,
    this.rating,
    this.category,
    this.positionMs = 0,
    this.durationMs = 0,
    this.playCount = 0,
    this.lastPlayedAt,
    this.updatedAt,
  });

  bool get hasMark => progress != null || rating != null;
  bool get hasAnyState => hasMark || (category != null && category!.isNotEmpty);

  factory JasmrUserState.fromMap(Map<String, Object?> map) => JasmrUserState(
    workId: map['work_id'] as String,
    progress: map['progress'] as String?,
    rating: (map['rating'] as num?)?.toInt(),
    category: map['category'] as String?,
    positionMs: (map['position_ms'] as num?)?.toInt() ?? 0,
    durationMs: (map['duration_ms'] as num?)?.toInt() ?? 0,
    playCount: (map['play_count'] as num?)?.toInt() ?? 0,
    lastPlayedAt: map['last_played_at'] as String?,
    updatedAt: map['updated_at'] as String?,
  );

  JasmrUserState copyWith({
    String? workId,
    String? progress,
    int? rating,
    String? category,
    int? positionMs,
    int? durationMs,
    int? playCount,
    String? lastPlayedAt,
    String? updatedAt,
  }) {
    return JasmrUserState(
      workId: workId ?? this.workId,
      progress: progress ?? this.progress,
      rating: rating ?? this.rating,
      category: category ?? this.category,
      positionMs: positionMs ?? this.positionMs,
      durationMs: durationMs ?? this.durationMs,
      playCount: playCount ?? this.playCount,
      lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toMap() => {
    'work_id': workId,
    'progress': progress,
    'rating': rating,
    'category': category,
    'position_ms': positionMs,
    'duration_ms': durationMs,
    'play_count': playCount,
    'last_played_at': lastPlayedAt,
    'updated_at': updatedAt ?? DateTime.now().toIso8601String(),
  };

  @override
  List<Object?> get props => [
    workId,
    progress,
    rating,
    category,
    positionMs,
    durationMs,
    playCount,
    lastPlayedAt,
    updatedAt,
  ];
}

/// Japanese ASMR 作品（来自 japaneseasmr.com）。
class JasmrWork extends Equatable {
  /// 本地主键：优先 RJ/RE 编号，否则使用 post_<站点文章ID>。
  final String id;
  final int? postId;
  final String title;
  final String? circle;
  final String? cv;
  final String? coverUrl;
  final String? pageUrl;
  final String? audioUrl;
  final String? releaseDate;
  final String? ageRating;
  final List<String> tags;
  final List<String> categories;
  final String? synopsis;
  final List<JasmrChapter> chapters;

  /// 序列化为 JSON 字符串，供本地播放列表/标记离线还原时使用。
  String toJsonString() => jsonEncode({
    'id': id,
    'postId': postId,
    'title': title,
    'circle': circle,
    'cv': cv,
    'coverUrl': coverUrl,
    'pageUrl': pageUrl,
    'audioUrl': audioUrl,
    'releaseDate': releaseDate,
    'ageRating': ageRating,
    'tags': tags,
    'categories': categories,
    'synopsis': synopsis,
    'chapters': chapters
        .map(
          (c) => {
            'startMs': c.startMs,
            'title': c.title,
          },
        )
        .toList(),
  });

  static JasmrWork? fromJsonString(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      return JasmrWork(
        id: json['id'] as String,
        postId: json['postId'] as int?,
        title: json['title'] as String? ?? '',
        circle: json['circle'] as String?,
        cv: json['cv'] as String?,
        coverUrl: json['coverUrl'] as String?,
        pageUrl: json['pageUrl'] as String?,
        audioUrl: json['audioUrl'] as String?,
        releaseDate: json['releaseDate'] as String?,
        ageRating: json['ageRating'] as String?,
        tags: (json['tags'] as List? ?? []).map((e) => '$e').toList(),
        categories: (json['categories'] as List? ?? [])
            .map((e) => '$e')
            .toList(),
        synopsis: json['synopsis'] as String?,
        chapters: (json['chapters'] as List? ?? [])
            .map(
              (e) => JasmrChapter(
                startMs: (e as Map)['startMs'] as int? ?? 0,
                title: '${e['title'] ?? ''}',
              ),
            )
            .toList(),
      );
    } catch (_) {
      return null;
    }
  }

  final String? progress;
  final int? rating;
  final String? category;
  final int positionMs;
  final int durationMs;

  const JasmrWork({
    required this.id,
    this.postId,
    required this.title,
    this.circle,
    this.cv,
    this.coverUrl,
    this.pageUrl,
    this.audioUrl,
    this.releaseDate,
    this.ageRating,
    this.tags = const [],
    this.categories = const [],
    this.synopsis,
    this.chapters = const [],
    this.progress,
    this.rating,
    this.category,
    this.positionMs = 0,
    this.durationMs = 0,
  });

  String get displayId => id;

  String get artistLine {
    final parts = <String>[];
    if (circle != null && circle!.trim().isNotEmpty) {
      parts.add(circle!.trim());
    }
    if (cv != null && cv!.trim().isNotEmpty) {
      parts.add('CV: ${cv!.trim()}');
    }
    return parts.join(' · ');
  }

  bool get hasMark => progress != null || rating != null;

  JasmrWork copyWith({
    String? id,
    int? postId,
    String? title,
    String? circle,
    String? cv,
    String? coverUrl,
    String? pageUrl,
    String? audioUrl,
    String? releaseDate,
    String? ageRating,
    List<String>? tags,
    List<String>? categories,
    String? synopsis,
    List<JasmrChapter>? chapters,
  }) {
    return JasmrWork(
      id: id ?? this.id,
      postId: postId ?? this.postId,
      title: title ?? this.title,
      circle: circle ?? this.circle,
      cv: cv ?? this.cv,
      coverUrl: coverUrl ?? this.coverUrl,
      pageUrl: pageUrl ?? this.pageUrl,
      audioUrl: audioUrl ?? this.audioUrl,
      releaseDate: releaseDate ?? this.releaseDate,
      ageRating: ageRating ?? this.ageRating,
      tags: tags ?? this.tags,
      categories: categories ?? this.categories,
      synopsis: synopsis ?? this.synopsis,
      chapters: chapters ?? this.chapters,
      progress: progress,
      rating: rating,
      category: category,
      positionMs: positionMs,
      durationMs: durationMs,
    );
  }

  /// 合并本地收藏/评分状态，不修改数据库中的作品信息。
  JasmrWork withState(JasmrUserState? state) {
    return JasmrWork(
      id: id,
      postId: postId,
      title: title,
      circle: circle,
      cv: cv,
      coverUrl: coverUrl,
      pageUrl: pageUrl,
      audioUrl: audioUrl,
      releaseDate: releaseDate,
      ageRating: ageRating,
      tags: tags,
      categories: categories,
      synopsis: synopsis,
      chapters: chapters,
      progress: state?.progress,
      rating: state?.rating,
      category: state?.category,
      positionMs: state?.positionMs ?? 0,
      durationMs: state?.durationMs ?? 0,
    );
  }

  Map<String, Object?> toDbMap() => {
    'id': id,
    'post_id': postId,
    'title': title,
    'circle': circle,
    'cv': cv,
    'cover_url': coverUrl,
    'page_url': pageUrl,
    'audio_url': audioUrl,
    'release_date': releaseDate,
    'age_rating': ageRating,
    'tags': tags.join('\n'),
    'categories': categories.join('\n'),
    'synopsis': synopsis,
    'updated_at': DateTime.now().toIso8601String(),
  };

  factory JasmrWork.fromDbMap(
    Map<String, Object?> map, {
    List<JasmrChapter> chapters = const [],
    JasmrUserState? state,
  }) {
    List<String> parseList(Object? raw) {
      if (raw is! String || raw.trim().isEmpty) return const [];
      return raw
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }

    return JasmrWork(
      id: map['id'] as String,
      postId: (map['post_id'] as num?)?.toInt(),
      title: map['title'] as String? ?? '',
      circle: map['circle'] as String?,
      cv: map['cv'] as String?,
      coverUrl: map['cover_url'] as String?,
      pageUrl: map['page_url'] as String?,
      audioUrl: map['audio_url'] as String?,
      releaseDate: map['release_date'] as String?,
      ageRating: map['age_rating'] as String?,
      tags: parseList(map['tags']),
      categories: parseList(map['categories']),
      synopsis: map['synopsis'] as String?,
      chapters: chapters,
      progress: state?.progress,
      rating: state?.rating,
      category: state?.category,
      positionMs: state?.positionMs ?? 0,
      durationMs: state?.durationMs ?? 0,
    );
  }

  @override
  List<Object?> get props => [
    id,
    postId,
    title,
    circle,
    cv,
    coverUrl,
    pageUrl,
    audioUrl,
    releaseDate,
    ageRating,
    tags,
    categories,
    synopsis,
    chapters,
    progress,
    rating,
    category,
    positionMs,
    durationMs,
  ];
}
