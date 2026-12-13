import 'dart:async';
import 'dart:io' as io;

import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;

import 'subtitle_database.dart';
import 'subtitle_legacy_cache.dart';
import 'subtitle_library_access.dart';
import 'subtitle_library_migrator.dart';
import 'subtitle_library_rules.dart';
import 'subtitle_storage_path_policy.dart';

/// All physical subtitle writes and reads pass this boundary. External picker
/// and network waits happen before acquiring it. Tests use the same production
/// implementation with a memory filesystem and real SQLite.
class SubtitleLibraryStorage {
  SubtitleLibraryStorage({
    required this.rootPath,
    required this.database,
    FileSystem? fileSystem,
    this.log,
  }) : fs = fileSystem ?? const LocalFileSystem();
  final String rootPath;
  final SubtitleDatabase database;
  final FileSystem fs;
  final void Function(String)? log;
  static final _accessZone = Object();
  SubtitleStoragePathPolicy get policy => database.policy;
  SubtitleLibraryMigrator get migrator => SubtitleLibraryMigrator(
    database: database,
    rootPath: rootPath,
    fileSystem: fs,
    log: log,
  );

  Future<T> access<T>(Future<T> Function() action) {
    if (Zone.current[_accessZone] == rootPath) return action();
    return SubtitleLibraryAccess.run(() async {
      if (await fs.type(rootPath, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const SubtitleStoragePathException('字幕库根目录不能是符号链接');
      }
      await fs.directory(rootPath).create(recursive: true);
      // OS lock protects another app process. The queue also protects
      // operations in this isolate, which an advisory file lock cannot do.
      io.RandomAccessFile? lock;
      try {
        if (fs is LocalFileSystem) {
          if (await fs.type(
                fs.path.join(rootPath, '.kikoflu-lock'),
                followLinks: false,
              ) ==
              FileSystemEntityType.link) {
            throw const SubtitleStoragePathException('字幕库锁文件不能是符号链接');
          }
          lock = await io.File(
            fs.path.join(rootPath, '.kikoflu-lock'),
          ).open(mode: io.FileMode.append);
          await lock.lock(io.FileLock.blockingExclusive);
        }
        final first = await database.getMeta('migration_version') == null;
        if (first) await _importLegacyCache();
        final dirty = await database.getMeta('path_dirty') == '1';
        await migrator.migrate(
          force: dirty || first,
          reconcile: () => _reconcile(indexNew: dirty || first),
        );
        if (first) await database.setMeta('migration_version', '1');
        if (dirty) await database.setMeta('path_dirty', '0');
        return await runZoned(action, zoneValues: {_accessZone: rootPath});
      } finally {
        if (lock != null) {
          try {
            await lock.unlock();
          } finally {
            await lock.close();
          }
        }
      }
    });
  }

  Future<void> initialize() => access(() async {});
  Future<void> rescan() => access(
    () => migrator.migrate(
      force: true,
      reconcile: () => _reconcile(indexNew: true),
    ),
  );

  // Never clear a v2 index on refresh. Missing files may be temporarily
  // unavailable. Keep their rows and all metadata until an explicit delete.
  Future<int> _reconcile({required bool indexNew}) async {
    final db = await database.database;
    // Only inspect noncanonical rows. A previous OS may already have
    // normalized the disk name while leaving the v2 reference unchanged.
    final aliases = <String, int?>{};
    var after = 0;
    while (true) {
      final rows = await db.query(
        'subtitle_files',
        columns: ['id', 'relative_path'],
        where: 'id > ?',
        whereArgs: [after],
        limit: 128,
        orderBy: 'id',
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        final path = row['relative_path'] as String;
        final normalized = policy.normalizeUnicode(path);
        if (path == normalized) continue;
        final actual = await existingFile(path);
        if (actual == null || actual != absolute(normalized)) continue;
        // Leave multiple references intact rather than choosing a winner.
        aliases[normalized] = aliases.containsKey(normalized)
            ? null
            : row['id'] as int;
      }
      after = rows.last['id'] as int;
    }
    var conflicts = 0;
    for (final entry in aliases.entries) {
      if (entry.value == null) {
        conflicts++;
        continue;
      }
      final updated = await db.update(
        'subtitle_files',
        {'relative_path': entry.key},
        where: 'id = ?',
        whereArgs: [entry.value],
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      if (updated == 0) conflicts++;
    }
    if (!indexNew) return conflicts;
    Future<void> visit(Directory dir, String prefix) async {
      await for (final entry in dir.list(followLinks: false)) {
        final name = fs.path.basename(entry.path);
        if (name.startsWith('.kikoflu-')) continue;
        final path = '$prefix$name';
        if (entry is Directory) {
          await visit(entry, '$path/');
        } else if (entry is File &&
            SubtitleLibraryRules.extensions.contains(
              fs.path.extension(name).toLowerCase(),
            ) &&
            !aliases.containsKey(path) &&
            !await database.containsPath(path)) {
          await indexFile(path);
        }
      }
    }

    await visit(fs.directory(rootPath), '');
    return conflicts;
  }

  /// Download-root relocation publishes a fully verified copy. The old
  /// library is retained for recovery until the user chooses to remove it.
  /// A failed/partial copy never becomes the selected root or overwrites one.
  Future<void> copyTo(String destination) => access(() async {
    if (fs.path.equals(rootPath, destination) ||
        fs.path.isWithin(rootPath, destination)) {
      throw const SubtitleStoragePathException('目标目录不能位于原字幕库内部');
    }
    final id = await migrator.libraryId();
    Future<bool> sameLibrary() async {
      if (await fs.type(destination, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
      final previous = fs.file(
        fs.path.join(destination, SubtitleLibraryMigrator.markerName),
      );
      return await fs.type(previous.path, followLinks: false) ==
              FileSystemEntityType.file &&
          await previous.readAsString() == id;
    }

    if (await fs.type(destination, followLinks: false) !=
            FileSystemEntityType.notFound &&
        !await sameLibrary()) {
      throw const SubtitleStoragePathException('目标已有其他字幕库，请选择空目录；原库已保留');
    }
    final parent = fs.directory(fs.path.dirname(destination));
    await parent.create(recursive: true);
    final realParent = await parent.resolveSymbolicLinks();
    final realRoot = await fs.directory(rootPath).resolveSymbolicLinks();
    if (fs.path.equals(realParent, realRoot) ||
        fs.path.isWithin(realRoot, realParent) ||
        fs.path.equals(
          fs.path.join(realParent, fs.path.basename(destination)),
          realRoot,
        )) {
      throw const SubtitleStoragePathException('目标目录与原字幕库重叠');
    }
    final stage = await parent.createTemp('.kikoflu-transfer-');
    // Keep an incomplete copy if interrupted. Source is never deleted.
    await for (final entry
        in fs.directory(rootPath).list(recursive: true, followLinks: false)) {
      final relative = fs.path.relative(entry.path, from: rootPath);
      if (relative == '.kikoflu-lock' ||
          relative == SubtitleLibraryMigrator.copyMarker) {
        continue;
      }
      final output = fs.path.join(stage.path, relative);
      // Different volumes can equate more Unicode spellings than Dart's
      // lowercase key (e.g. ss/ß). Probe the destination filesystem itself;
      // per-file hashes alone cannot detect a later copy overwriting it.
      if (await fs.type(output, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw SubtitleStoragePathException('目标卷名称冲突，原库及副本已保留: $relative');
      }
      if (entry is Directory) {
        await fs.directory(output).create(recursive: true);
      } else if (entry is File) {
        await fs.file(output).parent.create(recursive: true);
        await entry.copy(output);
        final before = await sha256.bind(entry.openRead()).first;
        final after = await sha256.bind(fs.file(output).openRead()).first;
        if (before != after) {
          throw const SubtitleStoragePathException('字幕库副本校验失败');
        }
      } else if (entry is Link) {
        await fs.link(output).parent.create(recursive: true);
        await fs.link(output).create(await entry.target());
      }
    }
    await SubtitleLibraryMigrator(
      database: database,
      rootPath: stage.path,
      fileSystem: fs,
    ).markCopy();
    if (await fs.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      if (!await sameLibrary()) {
        throw const SubtitleStoragePathException('目标已被占用，保留源库和副本');
      }
      // Returning to a prior root (or retrying after publication) preserves
      // that entire older copy, including files added outside the app.
      final previous = await parent.createTemp('.kikoflu-previous-library-');
      await fs
          .directory(destination)
          .rename(fs.path.join(previous.path, 'library'));
      log?.call('[SubtitleLibrary] 原目标字幕库保留于 ${previous.path}');
    }
    await stage.rename(destination);
  });

  /// A v1 JSON cache contains only an index, but import its raw references
  /// before migration so missing entries are preserved. Keep the original
  /// cache on disk for recovery; never delete it to hide an import error.
  Future<void> _importLegacyCache() async {
    if (await database.getMeta('legacy_json_imported') != null) return;
    final file = fs.file(fs.path.join(rootPath, 'library_cache.json'));
    if (await fs.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      await database.setMeta('legacy_json_imported', 'absent');
      return;
    }
    final db = await database.database;
    try {
      await db.transaction((txn) async {
        await for (final map in subtitleLegacyLeaves(file.openRead())) {
          final path = (map['path'] as String).replaceAll('\\', '/');
          const boundary = '/subtitle_library/';
          final at = path.lastIndexOf(boundary);
          final relative = at < 0 ? path : path.substring(at + boundary.length);
          final found = await txn.query(
            'subtitle_files',
            columns: ['id'],
            where: 'relative_path = ?',
            whereArgs: [relative],
            limit: 1,
          );
          if (found.isNotEmpty) continue;
          await txn.insert('subtitle_files', {
            'file_name': map['title'] ?? relative.split('/').last,
            'relative_path': relative,
            'work_id': SubtitleDatabase.workId(relative),
            'category': relative.split('/').first,
            'file_size': map['size'] ?? 0,
            'modified_at': map['modified'],
          });
        }
        await txn.insert('library_meta', {
          'key': 'legacy_json_imported',
          'value': 'complete',
        });
      });
    } on FormatException catch (error) {
      log?.call('[SubtitleLibrary] 旧 JSON 缓存不可读，保留原文件: $error');
      await database.setMeta('legacy_json_imported', 'unreadable-preserved');
    }
  }

  String absolute(String relative) =>
      SubtitleStoragePathPolicy.existingPath(rootPath, relative, fs.path);

  Future<void> validateAncestors(
    String relative, {
    bool includeLeaf = false,
  }) async {
    absolute(relative);
    final parts = relative.split('/');
    var current = rootPath;
    for (var i = 0; i < parts.length - (includeLeaf ? 0 : 1); i++) {
      current = fs.path.join(current, parts[i]);
      if (await fs.type(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const SubtitleStoragePathException('不跟随字幕库中的符号链接');
      }
    }
  }

  Future<String?> existingDirectory(String parent, String name) async {
    // An external component containing a separator must be escaped on write.
    if (name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      return null;
    }
    if (await fs.type(absolute(parent), followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    await validateAncestors(parent, includeLeaf: true);
    final key = policy.normalizeUnicode(name);
    String? found;
    await for (final entry
        in fs.directory(absolute(parent)).list(followLinks: false)) {
      if (entry is! Directory) continue;
      final candidate = fs.path.basename(entry.path);
      if (candidate.startsWith('.kikoflu-')) continue;
      if (candidate == name) return '$parent/$name';
      if (policy.normalizeUnicode(candidate) == key) {
        if (found != null) return null;
        found = '$parent/$candidate';
      }
    }
    return found;
  }

  Future<String> availableName(
    String parent,
    String raw, {
    String? identity,
  }) async {
    final name = policy.normalizeComponent(raw, sanitize: true);
    if (parent.isNotEmpty) {
      await validateAncestors(parent, includeLeaf: true);
      parent = await _resolveRelative(parent, createParents: true);
    }
    final dir = fs.directory(parent.isEmpty ? rootPath : absolute(parent));
    await dir.create(recursive: true);
    var candidate = name;
    var counter = 0;
    while (true) {
      var occupied = false;
      final key = policy.canonicalKey(candidate);
      await for (final entity in dir.list(followLinks: false)) {
        try {
          if (policy.canonicalKey(fs.path.basename(entity.path)) == key) {
            occupied = true;
            break;
          }
        } on SubtitleStoragePathException {
          // Legacy invalid names are still physical occupants.
        }
      }
      final relative = parent.isEmpty ? candidate : '$parent/$candidate';
      if (!occupied &&
          !await database.containsPath(relative) &&
          await fs.type(absolute(relative), followLinks: false) ==
              FileSystemEntityType.notFound) {
        return relative;
      }
      counter++;
      final suffix = SubtitleStoragePathPolicy.stableSuffix(identity ?? raw);
      candidate = policy.withSuffix(
        name,
        counter == 1 ? suffix : '$suffix-$counter',
      );
    }
  }

  Future<String> saveBytes(
    String fileName,
    List<int> bytes, {
    bool Function()? stillCurrent,
  }) => writeBytes('已保存', fileName, bytes, stillCurrent: stillCurrent);

  Future<String> writeBytes(
    String parent,
    String fileName,
    List<int> bytes, {
    bool Function()? stillCurrent,
  }) => access(() async {
    if (stillCurrent != null && !stillCurrent()) {
      throw const SubtitleWriteCancelled();
    }
    final relative = await availableName(parent, fileName);
    await validateAncestors(relative);
    final wasDirty = await database.getMeta('path_dirty') == '1';
    await database.setMeta('path_dirty', '1');
    final staging = await fs.directory(rootPath).createTemp('.kikoflu-write-');
    final temp = fs.file(fs.path.join(staging.path, 'content'));
    try {
      await temp.writeAsBytes(bytes, flush: true);
      if (stillCurrent != null && !stillCurrent()) {
        if (!wasDirty) await database.setMeta('path_dirty', '0');
        throw const SubtitleWriteCancelled();
      }
      // No await between final ownership/existence checks and publication.
      final destination = absolute(relative);
      if (fs.typeSync(destination, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const SubtitleStoragePathException('目标已被占用');
      }
      temp.renameSync(destination);
      await indexFile(relative, displayName: fileName);
      if (!wasDirty) await database.setMeta('path_dirty', '0');
      return destination;
    } finally {
      if (await temp.exists()) await temp.delete();
      await staging.delete();
    }
  });

  Future<void> indexFile(String relative, {String? displayName}) async {
    final stat = await fs.file(absolute(relative)).stat();
    final parts = relative.split('/');
    await database.insertFile(
      SubtitleFileRecord(
        fileName: displayName ?? parts.last,
        relativePath: relative,
        category: parts.length > 1 ? parts.first : '',
        workId: SubtitleDatabase.workId(relative),
        fileSize: stat.size,
        modifiedAt: stat.modified.toIso8601String(),
      ),
    );
  }

  Future<String> copyFile(File source, String parent, {String? name}) async {
    final relative = await availableName(
      parent,
      name ?? fs.path.basename(source.path),
      identity: source.path,
    );
    await validateAncestors(relative);
    final staging = await fs.directory(rootPath).createTemp('.kikoflu-copy-');
    final wasDirty = await database.getMeta('path_dirty') == '1';
    await database.setMeta('path_dirty', '1');
    final temp = fs.file(fs.path.join(staging.path, 'content'));
    try {
      await source.copy(temp.path);
      if (await fs.type(absolute(relative), followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const SubtitleStoragePathException('目标已被占用');
      }
      await temp.rename(absolute(relative));
      await indexFile(
        relative,
        displayName: name ?? fs.path.basename(source.path),
      );
      if (!wasDirty) await database.setMeta('path_dirty', '0');
      return relative;
    } finally {
      if (await temp.exists()) await temp.delete();
      await staging.delete();
    }
  }

  /// Keep existing names literal. An old database or picker may use a
  /// different canonical spelling. Only a unique equivalent is usable.
  Future<String> _resolveRelative(
    String raw, {
    bool createParents = false,
  }) async {
    absolute(raw);
    final result = <String>[];
    var parent = rootPath;
    final parts = raw.split('/');
    for (final name in parts) {
      var path = fs.path.join(parent, name);
      var type = await fs.type(path, followLinks: false);
      var actual = name;
      if (type == FileSystemEntityType.notFound ||
          policy.normalizeUnicode(name) != name) {
        String? match;
        final key = policy.normalizeUnicode(name);
        await for (final entry
            in fs.directory(parent).list(followLinks: false)) {
          final candidate = fs.path.basename(entry.path);
          if (candidate == name) {
            match = name;
            break;
          }
          if (policy.normalizeUnicode(candidate) != key) continue;
          if (match != null) {
            throw const SubtitleStoragePathException('存在多个等价名称');
          }
          match = candidate;
        }
        if (match == null && !createParents) {
          throw const SubtitleStoragePathException('字幕路径不存在');
        }
        actual = match ?? policy.normalizeComponent(name, sanitize: true);
        path = fs.path.join(parent, actual);
        type = await fs.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound && createParents) {
          await fs.directory(path).create();
          type = FileSystemEntityType.directory;
        }
      }
      if (type == FileSystemEntityType.link ||
          ((createParents || result.length < parts.length - 1) &&
              type != FileSystemEntityType.directory)) {
        throw const SubtitleStoragePathException('字幕库中存在链接或同名文件');
      }
      result.add(actual);
      parent = path;
    }
    return result.join('/');
  }

  String _relative(String path) {
    if (!fs.path.isWithin(rootPath, path)) {
      throw const SubtitleStoragePathException('路径不在字幕库内');
    }
    return fs.path.split(fs.path.relative(path, from: rootPath)).join('/');
  }

  Future<String> resolve(String path) => _resolveRelative(_relative(path));

  // Never substitute a different equivalent name for an obsolete selection.
  // Even an APFS exists() lookup can succeed for a different spelling.
  Future<String> _exact(String path) async {
    final relative = _relative(path);
    absolute(relative);
    var parent = rootPath;
    for (final name in relative.split('/')) {
      final found = await fs
          .directory(parent)
          .list(followLinks: false)
          .any(
            (entry) => entry is! Link && fs.path.basename(entry.path) == name,
          );
      if (!found) throw const SubtitleStoragePathException('选中的路径已变化');
      parent = fs.path.join(parent, name);
    }
    return relative;
  }

  Future<String?> existingFile(String relative) async {
    try {
      final path = absolute(await _resolveRelative(relative));
      return await fs.type(path, followLinks: false) ==
              FileSystemEntityType.file
          ? path
          : null;
    } on SubtitleStoragePathException {
      return null;
    }
  }

  Future<List<int>> readBytes(String path) => access(() async {
    final relative = await resolve(path);
    return fs.file(absolute(relative)).readAsBytes();
  });

  Future<void> delete(String path, {bool directory = false}) =>
      access(() async {
        final relative = await _exact(path);
        final type = await fs.type(absolute(relative), followLinks: false);
        if (!directory && type == FileSystemEntityType.file) {
          await fs.file(absolute(relative)).delete();
          await database.deleteByRelativePath(relative);
        } else if (directory && type == FileSystemEntityType.directory) {
          await fs.directory(absolute(relative)).delete(recursive: true);
          await database.deleteByRelativePathPrefix(relative);
        } else {
          throw const SubtitleStoragePathException('文件不存在');
        }
      });

  Future<void> rename(String path, String name) => access(() async {
    final source = await _exact(path);
    // A new name is one component, never an injected path.
    if (name.contains('/') || name.contains('\\')) {
      throw const SubtitleStoragePathException('名称不能包含路径分隔符');
    }
    final normalized = policy.normalizeComponent(name, sanitize: true);
    final slash = source.lastIndexOf('/');
    final target = slash < 0
        ? normalized
        : '${source.substring(0, slash)}/$normalized';
    await migrator.relocate(source, target);
  });

  Future<void> move(String path, String directory) => access(() async {
    final source = await _exact(path);
    final parent = directory == rootPath ? '' : await _exact(directory);
    if (parent == source || parent.startsWith('$source/')) {
      throw const SubtitleStoragePathException('不能移动到自身子目录');
    }
    final oldParent = source.contains('/')
        ? source.substring(0, source.lastIndexOf('/'))
        : '';
    if (oldParent == parent) return;
    final target = await availableName(
      parent,
      source.split('/').last,
      identity: source,
    );
    await migrator.relocate(source, target);
  });
}

class SubtitleWriteCancelled implements Exception {
  const SubtitleWriteCancelled();
}
