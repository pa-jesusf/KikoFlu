import 'dart:io';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'subtitle_library_rules.dart';
import 'subtitle_storage_path_policy.dart';

class SubtitleFileRecord {
  const SubtitleFileRecord({
    this.id,
    required this.fileName,
    required this.relativePath,
    required this.category,
    this.workId,
    this.fileSize = 0,
    this.modifiedAt,
    this.normalizedName,
  });
  final int? id;
  final String fileName;
  final String relativePath;
  final String category;
  final int? workId;
  final int fileSize;
  final String? modifiedAt;
  final String? normalizedName;

  Map<String, Object?> toMap() => {
    'file_name': fileName,
    'relative_path': relativePath,
    'category': category,
    'work_id': workId,
    'file_size': fileSize,
    'modified_at': modifiedAt,
    'normalized_name': normalizedName,
  };

  factory SubtitleFileRecord.fromMap(Map<String, Object?> map) =>
      SubtitleFileRecord(
        id: map['id'] as int?,
        fileName: map['file_name'] as String,
        relativePath: map['relative_path'] as String,
        category: map['category'] as String,
        workId: map['work_id'] as int?,
        fileSize: (map['file_size'] as int?) ?? 0,
        modifiedAt: map['modified_at'] as String?,
        normalizedName: map['normalized_name'] as String?,
      );
}

class SubtitleDatabase {
  SubtitleDatabase._() : policy = SubtitleStoragePathPolicy.currentPlatform();
  SubtitleDatabase.fromDatabase(Database db, {required this.policy})
    : _database = db;
  static final instance = SubtitleDatabase._();
  static const schemaVersion = 2;
  final SubtitleStoragePathPolicy policy;
  // Retry ambiguous names on explicit refresh or the next launch.
  String? deferredRepairRoot;
  Database? _database;
  Future<Database>? _opening;

  Future<Database> get database async {
    if (_database != null) return _database!;
    try {
      return _database = await (_opening ??= _open());
    } catch (_) {
      _opening = null;
      rethrow;
    }
  }

  Future<Database> _open() async {
    final String directory;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      directory = p.join(
        (await getApplicationDocumentsDirectory()).path,
        'KikoFlu',
      );
      await Directory(directory).create(recursive: true);
    } else {
      directory = await getDatabasesPath();
    }
    return openDatabase(
      p.join(directory, 'subtitle_library.db'),
      version: schemaVersion,
      onCreate: createSchema,
      onUpgrade: upgradeSchema,
    );
  }

  static Future<void> createSchema(Database db, int version) async {
    await db.execute('''
      CREATE TABLE subtitle_files (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        file_name TEXT NOT NULL,
        relative_path TEXT NOT NULL UNIQUE,
        category TEXT NOT NULL,
        work_id INTEGER,
        file_size INTEGER DEFAULT 0,
        modified_at TEXT,
        normalized_name TEXT,
        created_at TEXT DEFAULT (datetime('now'))
      )
    ''');

    await db.execute(
      'CREATE INDEX idx_files_work_id ON subtitle_files(work_id)',
    );
    await db.execute(
      'CREATE INDEX idx_files_category ON subtitle_files(category)',
    );

    await db.execute('''
      CREATE TABLE library_meta (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');
  }

  static Future<void> upgradeSchema(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      // v2: 移除 file_path 列，改用 relative_path 作为唯一键
      // SQLite 不支持直接 DROP COLUMN，需要重建表
      // v1 用绝对路径做唯一键。如果不同旧行共用相对路径，不能用
      // REPLACE 丢掉其中一行。让升级事务回滚，保留原库供排查。
      await db.execute(
        'ALTER TABLE subtitle_files RENAME TO subtitle_files_old',
      );
      await db.execute('''
        CREATE TABLE subtitle_files (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          file_name TEXT NOT NULL,
          relative_path TEXT NOT NULL UNIQUE,
          category TEXT NOT NULL,
          work_id INTEGER,
          file_size INTEGER DEFAULT 0,
          modified_at TEXT,
          normalized_name TEXT,
          created_at TEXT DEFAULT (datetime('now'))
        )
      ''');
      await db.execute('''
        INSERT INTO subtitle_files
          (id, file_name, relative_path, category, work_id, file_size,
           modified_at, normalized_name, created_at)
        SELECT id, file_name, relative_path, category, work_id, file_size,
               modified_at, normalized_name, created_at
        FROM subtitle_files_old
      ''');
      await db.execute('DROP TABLE subtitle_files_old');
      await db.execute(
        'CREATE INDEX idx_files_work_id ON subtitle_files(work_id)',
      );
      await db.execute(
        'CREATE INDEX idx_files_category ON subtitle_files(category)',
      );
    }
  }

  // A scan may discover a file already indexed by an older version. Preserve
  // the existing row verbatim, including its id, display name and timestamps.
  Future<void> insertFile(SubtitleFileRecord record) async {
    final db = await database;
    await db.insert(
      'subtitle_files',
      record.toMap(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  // The BINARY range covers precisely "directory/" and its descendants.
  // '/' is immediately followed by '0' in UTF-8. LIKE would interpret % and _.
  static const descendants = 'relative_path >= ? AND relative_path < ?';
  static List<String> bounds(String path) => ['$path/', '${path}0'];

  Future<bool> containsPath(String path, {bool directory = false}) async {
    final db = await database;
    final rows = await db.query(
      'subtitle_files',
      columns: ['id'],
      where: directory
          ? 'relative_path = ? OR ($descendants)'
          : 'relative_path = ?',
      whereArgs: [path, if (directory) ...bounds(path)],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<int> deleteByRelativePath(String relative) async {
    final db = await database;
    return db.delete(
      'subtitle_files',
      where: 'relative_path = ?',
      whereArgs: [relative],
    );
  }

  Future<int> deleteByRelativePathPrefix(String relative) async {
    final db = await database;
    return db.delete(
      'subtitle_files',
      where: descendants,
      whereArgs: bounds(relative),
    );
  }

  /// Only a deliberate user move/rename changes classification or titles.
  static Future<void> moveReferences(
    Transaction txn,
    String source,
    String target, {
    required bool directory,
    required bool repair,
  }) async {
    if (repair) {
      if (directory) {
        await txn.rawUpdate(
          'UPDATE subtitle_files SET relative_path = ? || substr(relative_path, length(?) + 1) '
          'WHERE $descendants',
          [target, source, ...bounds(source)],
        );
      } else {
        await txn.update(
          'subtitle_files',
          {'relative_path': target},
          where: 'relative_path = ?',
          whereArgs: [source],
        );
      }
      return;
    }
    var after = 0;
    while (true) {
      final rows = await txn.query(
        'subtitle_files',
        columns: ['id', 'relative_path'],
        where: directory
            ? 'id > ? AND $descendants'
            : 'id > ? AND relative_path = ?',
        whereArgs: [after, if (directory) ...bounds(source) else source],
        limit: 128,
        orderBy: 'id',
      );
      if (rows.isEmpty) return;
      for (final row in rows) {
        final old = row['relative_path'] as String;
        final path = target + old.substring(source.length);
        final parts = path.split('/');
        await txn.update(
          'subtitle_files',
          {
            'relative_path': path,
            if (!directory && parts.last != old.split('/').last)
              'file_name': parts.last,
            'category': parts.length > 1 ? parts.first : '',
            'work_id': workId(path),
          },
          where: 'id = ? AND relative_path = ?',
          whereArgs: [row['id'], old],
        );
      }
      after = rows.last['id'] as int;
    }
  }

  static int? workId(String relative) {
    final parts = relative.split('/');
    if (parts.length < 2) return null;
    final legacy = SubtitleLibraryRules.legacyWorkId(parts.first);
    if (legacy != null) return legacy;
    final match = RegExp(r'[RrBbVv][Jj]0*(\d+)').firstMatch(parts[1]);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  // ==================== 查询 ====================

  /// 获取所有文件记录
  Future<List<Map<String, dynamic>>> getAllFiles() async {
    final db = await database;
    return await db.query('subtitle_files', orderBy: 'relative_path');
  }

  /// 按 workId 查询
  Future<List<SubtitleFileRecord>> getFilesByWorkId(int workId) async {
    final db = await database;
    final results = await db.query(
      'subtitle_files',
      where: 'work_id = ?',
      whereArgs: [workId],
      orderBy: 'id DESC',
    );
    return results.map((m) => SubtitleFileRecord.fromMap(m)).toList();
  }

  /// 按分类查询
  Future<List<SubtitleFileRecord>> getFilesByCategory(String category) async {
    final db = await database;
    final results = await db.query(
      'subtitle_files',
      where: 'category = ?',
      whereArgs: [category],
      orderBy: 'id DESC',
    );
    return results.map((m) => SubtitleFileRecord.fromMap(m)).toList();
  }

  /// 获取所有不重复的 workId
  Future<Set<int>> getDistinctWorkIds() async {
    final db = await database;
    final results = await db.rawQuery(
      'SELECT DISTINCT work_id FROM subtitle_files WHERE work_id IS NOT NULL',
    );
    return results.map((r) => r['work_id'] as int).toSet();
  }

  /// 获取已解析目录下的文件夹名列表
  Future<List<String>> getParsedFolderNames(String parsedCategory) async {
    final db = await database;
    final results = await db.rawQuery(
      '''
      SELECT DISTINCT
        CASE
          WHEN INSTR(SUBSTR(relative_path, LENGTH(?) + 2), '/') > 0
          THEN SUBSTR(SUBSTR(relative_path, LENGTH(?) + 2), 1,
               INSTR(SUBSTR(relative_path, LENGTH(?) + 2), '/') - 1)
          ELSE SUBSTR(relative_path, LENGTH(?) + 2)
        END as folder_name
      FROM subtitle_files
      WHERE category = ?
    ''',
      [
        parsedCategory,
        parsedCategory,
        parsedCategory,
        parsedCategory,
        parsedCategory,
      ],
    );
    return results
        .map((r) => r['folder_name'] as String)
        .where((name) => name.isNotEmpty && name.contains('.') == false)
        .toList();
  }

  /// 获取文件记录数量
  Future<int> getFileCount() async {
    final db = await database;
    return Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM subtitle_files'),
        ) ??
        0;
  }

  // ==================== 元数据 ====================

  Future<String?> getMeta(String key) async {
    final db = await database;
    final results = await db.query(
      'library_meta',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (results.isEmpty) return null;
    return results.first['value'] as String?;
  }

  Future<void> setMeta(String key, String value) async {
    final db = await database;
    await db.insert('library_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
