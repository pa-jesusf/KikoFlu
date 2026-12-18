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
    return openDatabase(
      path,
      version: 2,
      onCreate: _createDB,
      onUpgrade: _upgradeDB,
    );
  }

  /// v2：新增 ASMR.one 本地标记、混合播放列表条目和同步元信息。
  Future<void> _upgradeDB(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await _createLocalMarkTables(db);
    }
  }

  Future<void> _createLocalMarkTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS asmr_marks (
        work_id INTEGER PRIMARY KEY,
        state TEXT,
        rating INTEGER,
        title TEXT,
        circle TEXT,
        cv TEXT,
        cover_url TEXT,
        payload TEXT,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS playlist_items (
        playlist_id TEXT NOT NULL,
        source TEXT NOT NULL,
        ref_id TEXT NOT NULL,
        title TEXT,
        cover_url TEXT,
        payload TEXT,
        added_at INTEGER NOT NULL,
        PRIMARY KEY (playlist_id, source, ref_id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_meta (
        k TEXT PRIMARY KEY,
        v TEXT
      )
    ''');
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
    await _createLocalMarkTables(db);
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

  /// 关闭数据库连接（不会主动打开数据库）。下次访问 [database] 会自动重开。
  Future<void> close() async {
    final db = _database;
    _database = null;
    if (db != null && db.isOpen) {
      await db.close();
    }
  }

  // ---------------------------------------------------------------------
  // ASMR.one 的本地标记（本地优先，只有手动同步时才会从服务器更新）
  // ---------------------------------------------------------------------

  Future<void> upsertAsmrMark({
    required int workId,
    String? state,
    int? rating,
    required String title,
    String? circle,
    String? cv,
    String? coverUrl,
    String? payload,
  }) async {
    final db = await database;
    // state / rating 都为空表示这条标记被清除。
    if ((state == null || state.isEmpty) && rating == null) {
      await db.delete('asmr_marks', where: 'work_id = ?', whereArgs: [workId]);
      return;
    }
    await db.insert('asmr_marks', {
      'work_id': workId,
      'state': state,
      'rating': rating,
      'title': title,
      'circle': circle,
      'cv': cv,
      'cover_url': coverUrl,
      'payload': payload,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 同步时写入服务器上的标记，但不触碰 Japanese ASMR 的任何数据。
  Future<int> replaceAsmrMarks(List<Map<String, Object?>> rows) async {
    final db = await database;
    final batch = db.batch();
    for (final row in rows) {
      batch.insert(
        'asmr_marks',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
    return rows.length;
  }

  Future<List<Map<String, Object?>>> getAsmrMarks() async {
    final db = await database;
    return db.query('asmr_marks', orderBy: 'updated_at DESC');
  }

  Future<Map<String, Object?>?> getAsmrMark(int workId) async {
    final db = await database;
    final rows = await db.query(
      'asmr_marks',
      where: 'work_id = ?',
      whereArgs: [workId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> deleteAsmrMark(int workId) async {
    final db = await database;
    await db.delete('asmr_marks', where: 'work_id = ?', whereArgs: [workId]);
  }

  // ---------------------------------------------------------------------
  // 混合播放列表：只存本地条目（Japanese ASMR 或其他无法写回服务器的作品）
  // ---------------------------------------------------------------------

  Future<void> addPlaylistItem({
    required String playlistId,
    required String source,
    required String refId,
    required String title,
    String? coverUrl,
    String? payload,
  }) async {
    final db = await database;
    await db.insert('playlist_items', {
      'playlist_id': playlistId,
      'source': source,
      'ref_id': refId,
      'title': title,
      'cover_url': coverUrl,
      'payload': payload,
      'added_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> removePlaylistItem({
    required String playlistId,
    required String source,
    required String refId,
  }) async {
    final db = await database;
    await db.delete(
      'playlist_items',
      where: 'playlist_id = ? AND source = ? AND ref_id = ?',
      whereArgs: [playlistId, source, refId],
    );
  }

  Future<List<Map<String, Object?>>> getPlaylistItems(String playlistId) async {
    final db = await database;
    return db.query(
      'playlist_items',
      where: 'playlist_id = ?',
      whereArgs: [playlistId],
      orderBy: 'added_at DESC',
    );
  }

  /// 本地条目总数（用于在手写歌单里展示"本地 N 首"）。
  Future<Map<String, int>> getPlaylistItemCounts() async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT playlist_id, COUNT(*) AS c FROM playlist_items GROUP BY playlist_id',
    );
    return {
      for (final row in rows)
        row['playlist_id'] as String: (row['c'] as num).toInt(),
    };
  }

  Future<String?> getMeta(String key) async {
    final db = await database;
    final rows = await db.query(
      'local_meta',
      where: 'k = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['v'] as String?;
  }

  Future<void> setMeta(String key, String value) async {
    final db = await database;
    await db.insert('local_meta', {
      'k': key,
      'v': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 本地数据库文件的完整路径（备份/恢复时使用）。
  Future<String> getDatabasePath() async {
    final String dirPath;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final appDocDir = await getApplicationDocumentsDirectory();
      dirPath = join(appDocDir.path, 'KikoFlu');
      await Directory(dirPath).create(recursive: true);
    } else {
      dirPath = await getDatabasesPath();
    }
    return join(dirPath, _dbName);
  }

  /// 本地数据统计（标记数 / Japanese ASMR 本地状态数 / 播放列表本地条目数）。
  Future<Map<String, int>> getLocalDataStats() async {
    final db = await database;
    final marks =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM asmr_marks'),
        ) ??
        0;
    final jasmr =
        Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM jasmr_user_state WHERE progress IS NOT NULL OR rating IS NOT NULL OR category IS NOT NULL',
          ),
        ) ??
        0;
    final playlistItems =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM playlist_items'),
        ) ??
        0;
    return {'marks': marks, 'jasmr': jasmr, 'playlists': playlistItems};
  }
}
