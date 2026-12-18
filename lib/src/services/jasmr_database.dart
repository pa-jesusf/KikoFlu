import 'dart:io';

import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../models/jasmr_work.dart';

/// Japanese ASMR 的本地数据库：缓存作品信息、章节，以及本地收藏/评分/分类。
class JasmrDatabase {
  static final JasmrDatabase instance = JasmrDatabase._init();
  static Database? _database;

  static const String _dbName = 'jasmr_local.db';

  JasmrDatabase._init();

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _openDB();
    return _database!;
  }

  Future<Database> _openDB() async {
    final String dirPath;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final appDocDir = await getApplicationDocumentsDirectory();
      dirPath = join(appDocDir.path, 'KikoFlu');
      await Directory(dirPath).create(recursive: true);
    } else {
      dirPath = await getDatabasesPath();
    }
    final path = join(dirPath, _dbName);
    return openDatabase(path, version: 1, onCreate: _createDB);
  }

  Future<void> _createDB(Database db, int version) async {
    await db.execute('''
      CREATE TABLE jasmr_works (
        id TEXT PRIMARY KEY,
        post_id INTEGER,
        title TEXT NOT NULL,
        circle TEXT,
        cv TEXT,
        cover_url TEXT,
        page_url TEXT,
        audio_url TEXT,
        release_date TEXT,
        age_rating TEXT,
        tags TEXT,
        categories TEXT,
        synopsis TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE jasmr_chapters (
        work_id TEXT NOT NULL,
        chapter_index INTEGER NOT NULL,
        title TEXT NOT NULL,
        start_ms INTEGER NOT NULL,
        PRIMARY KEY (work_id, chapter_index)
      )
    ''');
    await db.execute('''
      CREATE TABLE jasmr_user_state (
        work_id TEXT PRIMARY KEY,
        progress TEXT,
        rating INTEGER,
        category TEXT,
        position_ms INTEGER NOT NULL DEFAULT 0,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        play_count INTEGER NOT NULL DEFAULT 0,
        last_played_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_jasmr_works_page_url ON jasmr_works(page_url)',
    );
  }

  /// 保存或更新作品信息。仅当传入作品带有章节时才替换章节表，
  /// 避免列表页摘要把详情页解析出的章节清空。
  Future<void> upsertWork(JasmrWork work) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert(
        'jasmr_works',
        work.toDbMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      if (work.chapters.isNotEmpty) {
        await txn.delete(
          'jasmr_chapters',
          where: 'work_id = ?',
          whereArgs: [work.id],
        );
        final batch = txn.batch();
        for (var i = 0; i < work.chapters.length; i++) {
          batch.insert(
            'jasmr_chapters',
            work.chapters[i].toMap(workId: work.id, index: i),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await batch.commit(noResult: true);
      }
    });
  }

  Future<JasmrWork?> getWork(String workId) async {
    final db = await database;
    final rows = await db.query(
      'jasmr_works',
      where: 'id = ?',
      whereArgs: [workId],
      limit: 1,
    );
    if (rows.isEmpty) return null;

    final chapterRows = await db.query(
      'jasmr_chapters',
      where: 'work_id = ?',
      whereArgs: [workId],
      orderBy: 'chapter_index ASC',
    );
    final chapters = chapterRows
        .map(JasmrChapter.fromMap)
        .toList(growable: false);
    final state = await getUserState(workId);
    return JasmrWork.fromDbMap(rows.first, chapters: chapters, state: state);
  }

  Future<JasmrUserState?> getUserState(String workId) async {
    final db = await database;
    final rows = await db.query(
      'jasmr_user_state',
      where: 'work_id = ?',
      whereArgs: [workId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return JasmrUserState.fromMap(rows.first);
  }

  Future<Map<String, JasmrUserState>> getUserStates(
    List<String> workIds,
  ) async {
    if (workIds.isEmpty) return const {};
    final db = await database;
    final uniqueIds = workIds.toSet().toList(growable: false);
    final placeholders = List.filled(uniqueIds.length, '?').join(',');
    final rows = await db.query(
      'jasmr_user_state',
      where: 'work_id IN ($placeholders)',
      whereArgs: uniqueIds,
    );
    return {
      for (final row in rows)
        row['work_id'] as String: JasmrUserState.fromMap(row),
    };
  }

  /// 更新本地标记（收藏状态/星级评分/分类）。传入 clearXxx 可清空对应字段。
  Future<JasmrUserState> updateMark(
    String workId, {
    String? progress,
    int? rating,
    String? category,
    bool clearProgress = false,
    bool clearRating = false,
    bool clearCategory = false,
  }) async {
    final db = await database;
    final existing =
        await getUserState(workId) ?? JasmrUserState(workId: workId);
    final now = DateTime.now().toIso8601String();

    final trimmedCategory = category?.trim();
    final newProgress = clearProgress ? null : (progress ?? existing.progress);
    final newRating = clearRating ? null : (rating ?? existing.rating);
    final newCategory = clearCategory
        ? null
        : (trimmedCategory != null && trimmedCategory.isNotEmpty
              ? trimmedCategory
              : (trimmedCategory == null ? existing.category : null));

    final updated = JasmrUserState(
      workId: workId,
      progress: newProgress,
      rating: newRating,
      category: newCategory,
      positionMs: existing.positionMs,
      durationMs: existing.durationMs,
      playCount: existing.playCount,
      lastPlayedAt: existing.lastPlayedAt,
      updatedAt: now,
    );
    await db.insert(
      'jasmr_user_state',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return updated;
  }

  /// 记录一次开始播放（播放次数 + 最后播放时间）。
  Future<void> recordPlayStart(String workId) async {
    final db = await database;
    final existing =
        await getUserState(workId) ?? JasmrUserState(workId: workId);
    final now = DateTime.now().toIso8601String();
    final updated = JasmrUserState(
      workId: workId,
      progress: existing.progress,
      rating: existing.rating,
      category: existing.category,
      positionMs: existing.positionMs,
      durationMs: existing.durationMs,
      playCount: existing.playCount + 1,
      lastPlayedAt: now,
      updatedAt: now,
    );
    await db.insert(
      'jasmr_user_state',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 更新最后播放位置，用于下次继续播放。
  Future<void> updatePlaybackPosition(
    String workId, {
    required int positionMs,
    int? durationMs,
  }) async {
    final db = await database;
    final existing =
        await getUserState(workId) ?? JasmrUserState(workId: workId);
    if (existing.positionMs == positionMs &&
        (durationMs == null || existing.durationMs == durationMs)) {
      return;
    }
    final updated = JasmrUserState(
      workId: workId,
      progress: existing.progress,
      rating: existing.rating,
      category: existing.category,
      positionMs: positionMs,
      durationMs: durationMs ?? existing.durationMs,
      playCount: existing.playCount,
      lastPlayedAt: existing.lastPlayedAt,
      updatedAt: DateTime.now().toIso8601String(),
    );
    await db.insert(
      'jasmr_user_state',
      updated.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 读取本地收藏列表（带收藏状态、分类、评分和关键词筛选）。
  Future<List<JasmrWork>> getLibraryWorks({
    String? progressFilter,
    String? categoryFilter,
    int minRating = 0,
    String keyword = '',
  }) async {
    final db = await database;
    final where = <String>[
      "(progress IS NOT NULL OR rating IS NOT NULL OR (category IS NOT NULL AND TRIM(category) != ''))",
    ];
    final args = <Object?>[];

    if (progressFilter != null && progressFilter.isNotEmpty) {
      where.add('progress = ?');
      args.add(progressFilter);
    }
    if (categoryFilter != null && categoryFilter.isNotEmpty) {
      where.add('category = ?');
      args.add(categoryFilter);
    }
    if (minRating > 0) {
      where.add('rating >= ?');
      args.add(minRating);
    }

    final keywordTrim = keyword.trim();
    if (keywordTrim.isNotEmpty) {
      where.add(
        'work_id IN (SELECT id FROM jasmr_works WHERE title LIKE ? OR circle LIKE ? OR cv LIKE ? OR id LIKE ?)',
      );
      final like = '%$keywordTrim%';
      args.addAll([like, like, like, like]);
    }

    final stateRows = await db.query(
      'jasmr_user_state',
      where: where.join(' AND '),
      whereArgs: args,
      orderBy: 'updated_at DESC',
    );

    final works = <JasmrWork>[];
    for (final row in stateRows) {
      final work = await getWork(row['work_id'] as String);
      if (work != null) works.add(work);
    }
    return works;
  }

  Future<List<String>> getCategories() async {
    final db = await database;
    final rows = await db.rawQuery(
      "SELECT DISTINCT category FROM jasmr_user_state WHERE category IS NOT NULL AND TRIM(category) != '' ORDER BY category COLLATE NOCASE",
    );
    return rows
        .map((row) => (row['category'] as String?)?.trim())
        .whereType<String>()
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }

  Future<void> close() async {
    final db = await database;
    await db.close();
    _database = null;
  }
}
