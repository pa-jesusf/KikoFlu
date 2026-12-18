import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/jasmr_work.dart';
import '../models/work.dart';
import '../services/jasmr_database.dart';
import 'auth_provider.dart';

/// 一条本地标记（两个来源共用一套展示结构）。
class LocalMarkEntry {
  final String source; // 'asmr' | 'jasmr'
  final String refId;
  final String title;
  final String? circle;
  final String? cv;
  final String? coverUrl;
  final String? state; // marked/listening/listened/replay/postponed
  final int? rating;
  final int updatedAt;
  final Work? work;
  final JasmrWork? jasmr;

  const LocalMarkEntry({
    required this.source,
    required this.refId,
    required this.title,
    this.circle,
    this.cv,
    this.coverUrl,
    this.state,
    this.rating,
    required this.updatedAt,
    this.work,
    this.jasmr,
  });

  bool get isAsmr => source == 'asmr';
}

class LocalMarksState {
  final List<LocalMarkEntry> entries;
  final bool isLoading;
  final bool isSyncing;
  final DateTime? lastSyncAt;
  final String? error;

  const LocalMarksState({
    this.entries = const [],
    this.isLoading = false,
    this.isSyncing = false,
    this.lastSyncAt,
    this.error,
  });

  LocalMarksState copyWith({
    List<LocalMarkEntry>? entries,
    bool? isLoading,
    bool? isSyncing,
    DateTime? lastSyncAt,
    String? error,
    bool clearError = false,
  }) {
    return LocalMarksState(
      entries: entries ?? this.entries,
      isLoading: isLoading ?? this.isLoading,
      isSyncing: isSyncing ?? this.isSyncing,
      lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      error: clearError ? null : (error ?? this.error),
    );
  }

  List<LocalMarkEntry> byState(String? state) {
    if (state == null || state.isEmpty) return entries;
    return entries.where((entry) => entry.state == state).toList();
  }
}

class LocalMarksNotifier extends StateNotifier<LocalMarksState> {
  final Ref _ref;
  static const String _lastSyncKey = 'asmr_marks_last_sync';

  LocalMarksNotifier(this._ref) : super(const LocalMarksState()) {
    load();
  }

  JasmrDatabase get _db => JasmrDatabase.instance;

  Future<void> load() async {
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      final entries = <LocalMarkEntry>[];

      // ASMR.one：本地表，payload 里保存了完整的 Work JSON。
      final asmrRows = await _db.getAsmrMarks();
      for (final row in asmrRows) {
        Work? work;
        final payload = row['payload'] as String?;
        if (payload != null && payload.isNotEmpty) {
          try {
            work = Work.fromJson(
              jsonDecode(payload) as Map<String, dynamic>,
            );
          } catch (_) {
            work = null;
          }
        }
        entries.add(
          LocalMarkEntry(
            source: 'asmr',
            refId: '${row['work_id']}',
            title: (row['title'] as String?) ?? work?.title ?? '',
            circle: row['circle'] as String?,
            cv: row['cv'] as String?,
            coverUrl: row['cover_url'] as String?,
            state: row['state'] as String?,
            rating: (row['rating'] as num?)?.toInt(),
            updatedAt: (row['updated_at'] as num?)?.toInt() ?? 0,
            work: work,
          ),
        );
      }

      // Japanese ASMR：本地库里的收藏 / 评分 / 分类。
      final jasmrWorks = await _db.getLibraryWorks();
      if (jasmrWorks.isNotEmpty) {
        final states = await _db.getUserStates(
          jasmrWorks.map((work) => work.id).toList(),
        );
        for (final work in jasmrWorks) {
          final userState = states[work.id];
          entries.add(
            LocalMarkEntry(
              source: 'jasmr',
              refId: work.id,
              title: work.title,
              circle: work.circle,
              cv: work.cv,
              coverUrl: work.coverUrl,
              state: userState?.progress,
              rating: userState?.rating,
              updatedAt:
                  DateTime.tryParse(userState?.updatedAt ?? '')
                      ?.millisecondsSinceEpoch ??
                  0,
              jasmr: work,
            ),
          );
        }
      }

      entries.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

      final lastSyncRaw = await _db.getMeta(_lastSyncKey);
      state = LocalMarksState(
        entries: entries,
        isLoading: false,
        lastSyncAt: DateTime.tryParse(lastSyncRaw ?? ''),
      );
    } catch (e) {
      state = state.copyWith(isLoading: false, error: e.toString());
    }
  }

  /// 手动同步 ASMR.one 的收藏与评分。只影响来源为 asmr 的本地记录，
  /// Japanese ASMR 的本地标记与播放列表条目完全不受影响。
  Future<int> syncAsmrOne() async {
    final auth = _ref.read(authProvider);
    if ((auth.host ?? '').isEmpty || (auth.token ?? '').isEmpty) {
      state = state.copyWith(error: 'ASMR.one 未登录，无法同步');
      return 0;
    }
    state = state.copyWith(isSyncing: true, clearError: true);
    try {
      final api = _ref.read(kikoeruApiServiceProvider);
      const filters = [
        'marked',
        'listening',
        'listened',
        'replay',
        'postponed',
      ];
      final rowsById = <int, Map<String, Object?>>{};
      const pageSize = 100;
      const maxPages = 5;

      for (final filter in filters) {
        for (var page = 1; page <= maxPages; page++) {
          final result = await api.getMyReviews(
            page: page,
            pageSize: pageSize,
            filter: filter,
          );
          final rawList =
              (result['works'] as List?) ??
              (result['reviews'] as List?) ??
              (result['data'] as List?) ??
              const [];
          if (rawList.isEmpty) break;

          for (final item in rawList) {
            if (item is! Map) continue;
            final workJson = item.containsKey('work')
                ? item['work'] as Map<String, dynamic>
                : Map<String, dynamic>.from(item);
            final work = Work.fromJson(workJson);
            final rating = work.userRating;
            rowsById[work.id] = {
              'work_id': work.id,
              'state': filter,
              'rating': rating,
              'title': work.title,
              'circle': work.name,
              'cv': work.vas
                  ?.map((va) => va.name)
                  .whereType<String>()
                  .join('、'),
              'cover_url': null,
              'payload': jsonEncode(workJson),
              'updated_at': DateTime.now().millisecondsSinceEpoch,
            };
          }
          if (rawList.length < pageSize) break;
        }
      }

      await _db.replaceAsmrMarks(rowsById.values.toList());
      final now = DateTime.now();
      await _db.setMeta(_lastSyncKey, now.toIso8601String());
      await load();
      state = state.copyWith(isSyncing: false, lastSyncAt: now);
      return rowsById.length;
    } catch (e) {
      state = state.copyWith(isSyncing: false, error: e.toString());
      return 0;
    }
  }

  /// 写入/更新 ASMR.one 作品的本地标记。
  Future<void> setAsmrMark(
    Work work, {
    String? state,
    int? rating,
  }) async {
    await _db.upsertAsmrMark(
      workId: work.id,
      state: state,
      rating: rating,
      title: work.title,
      circle: work.name,
      cv: work.vas?.map((va) => va.name).whereType<String>().join('、'),
      payload: jsonEncode(work.toJson()),
    );
    await load();
  }

  Future<Map<String, Object?>?> getAsmrMark(int workId) =>
      _db.getAsmrMark(workId);
}

final localMarksProvider =
    StateNotifierProvider<LocalMarksNotifier, LocalMarksState>((ref) {
      return LocalMarksNotifier(ref);
    });