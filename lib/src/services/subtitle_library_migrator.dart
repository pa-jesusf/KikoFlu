import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'subtitle_database.dart';
import 'subtitle_storage_path_policy.dart';

typedef SubtitleMigrationCheckpoint = Future<void> Function(String event);

/// Call under the library lock. Only the operation currently crossing the
/// filesystem/SQLite boundary is persisted. The next scan rediscovers the rest.
class SubtitleLibraryMigrator {
  SubtitleLibraryMigrator({
    required this.database,
    required this.rootPath,
    FileSystem? fileSystem,
    this.onCheckpoint,
    this.log,
  }) : fs = fileSystem ?? const LocalFileSystem();

  final SubtitleDatabase database;
  final String rootPath;
  final FileSystem fs;
  final SubtitleMigrationCheckpoint? onCheckpoint;
  final void Function(String)? log;
  static const markerName = '.kikoflu-library-id';
  static const copyMarker = '.kikoflu-copy-id';
  static const _pending = 'unicode_repair_pending';
  static const _version = 'unicode_repair_version';
  static const _missing = FileSystemEntityType.notFound;
  static final _random = Random.secure();
  static String _token() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  String absolute(String path) =>
      SubtitleStoragePathPolicy.existingPath(rootPath, path, fs.path);
  Future<FileSystemEntityType> _type(String path) =>
      fs.type(absolute(path), followLinks: false);

  // A partial write must never look like a published identity after a crash.
  Future<void> _publishMarker(String path, String token) async {
    final marker = fs.file(absolute(path));
    final temp = fs.file(
      fs.path.join(marker.parent.path, '.kikoflu-marker-${_token()}'),
    );
    await temp.create(exclusive: true);
    try {
      await temp.writeAsString(token, flush: true);
      await onCheckpoint?.call('beforeMarker');
      if (await _type(path) != _missing) {
        throw const SubtitleStoragePathException('目录标记已存在');
      }
      await temp.rename(marker.path);
    } finally {
      if (await fs.type(temp.path, followLinks: false) ==
          FileSystemEntityType.file) {
        await temp.delete();
      }
    }
  }

  Future<String> libraryId() async {
    final marker = fs.file(absolute(markerName));
    if (await _type(markerName) == _missing) {
      await _publishMarker(markerName, _token());
    }
    if (await _type(markerName) != FileSystemEntityType.file ||
        await marker.length() != 32) {
      throw const SubtitleStoragePathException('无法确认字幕库身份');
    }
    return marker.readAsString();
  }

  // Copies share a lineage for moving back to a previous location, but a
  // pending rename must be resumed on exactly one physical copy.
  Future<String> _rootIdentity() async {
    final family = await libraryId();
    if (await _type(copyMarker) == _missing) return family;
    final file = fs.file(absolute(copyMarker));
    if (await _type(copyMarker) != FileSystemEntityType.file ||
        await file.length() != 32) {
      throw const SubtitleStoragePathException('无法确认字幕库副本身份');
    }
    return '$family-${await file.readAsString()}';
  }

  Future<void> markCopy() => _publishMarker(copyMarker, _token());

  Future<void> migrate({
    bool force = false,
    Future<int> Function()? reconcile,
  }) async {
    final pending = await database.getMeta(_pending);
    if (pending != null) {
      final move = _Move.decode(pending);
      if (move.root != await _rootIdentity()) {
        throw const SubtitleStoragePathException('请先恢复尚未完成操作的原字幕库');
      }
      await _checkParents(move);
      await _resume(move);
    }
    final id = await _rootIdentity();
    final version = '1-${database.policy.unicodeForm.name}-$id';
    if (!force &&
        (await database.getMeta(_version) == version ||
            database.deferredRepairRoot == id)) {
      return;
    }

    // Invalidate an earlier successful scan before examining external changes.
    await database.setMeta(_version, 'checking');
    var conflicts = 0;
    var repaired = 0;
    Future<void> visit(Directory directory, String prefix) async {
      // Finish enumerating a batch before mutating the directory. APFS can
      // resolve both spellings to the same entry, so verify via a fresh list.
      final skipped = <String>{};
      while (true) {
        final batch = <(String, String, bool)>[];
        await for (final entry in directory.list(followLinks: false)) {
          final name = fs.path.basename(entry.path);
          final normalized = database.policy.normalizeUnicode(name);
          if (name == normalized ||
              (entry is! File && entry is! Directory) ||
              skipped.contains(name)) {
            continue;
          }
          final source = '$prefix$name';
          final target = '$prefix$normalized';
          final folder = entry is Directory;
          if (utf8.encode(normalized).length > 255) {
            skipped.add(name);
            if (conflicts++ < 10) {
              log?.call('[SubtitleLibrary] 保留冲突路径: $source');
            }
            continue;
          }
          batch.add((source, target, folder));
          if (batch.length == 128) break;
        }
        if (batch.isEmpty) break;
        // Two hard links can be identical and still occupy two names.
        // Check the directory entries once per batch, including on APFS.
        final targets = {for (final item in batch) item.$2: 0};
        await for (final entry in directory.list(followLinks: false)) {
          final name = database.policy.normalizeUnicode(
            fs.path.basename(entry.path),
          );
          final key = '$prefix$name';
          if (targets.containsKey(key)) targets[key] = targets[key]! + 1;
        }
        for (final (source, target, folder) in batch) {
          if (targets[target] != 1 ||
              await _occupied(source, target, folder, repair: true)) {
            skipped.add(p.posix.basename(source));
            if (conflicts++ < 10) {
              log?.call('[SubtitleLibrary] 保留冲突路径: $source');
            }
            continue;
          }
          await _begin(source, target, folder, id, repair: true);
          repaired++;
        }
        // A filesystem which ignores spelling-only changes must not spin.
        final expected = batch
            .where((item) => !skipped.contains(p.posix.basename(item.$1)))
            .map((item) => item.$2)
            .toSet();
        await for (final entry in directory.list(followLinks: false)) {
          expected.remove('$prefix${fs.path.basename(entry.path)}');
        }
        if (expected.isNotEmpty) {
          throw const SubtitleStoragePathException('文件系统未保存修复后的名称');
        }
      }
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! Directory) continue;
        final name = fs.path.basename(entry.path);
        if (name == database.policy.normalizeUnicode(name)) {
          await visit(entry, '$prefix$name/');
        }
      }
    }

    await visit(fs.directory(rootPath), '');
    if (reconcile != null) conflicts += await reconcile();
    log?.call('[SubtitleLibrary] 字幕路径修复 $repaired 项，未解决 $conflicts 项');
    database.deferredRepairRoot = conflicts == 0 ? null : id;
    if (conflicts == 0) {
      await database.setMeta(_version, version);
    }
  }

  Future<bool> _occupied(
    String source,
    String target,
    bool folder, {
    required bool repair,
  }) async {
    final type = await _type(target);
    if (type != _missing) {
      if (type == FileSystemEntityType.link ||
          !await fs.identical(absolute(source), absolute(target))) {
        return true;
      }
      if (!repair &&
          await fs
              .file(absolute(target))
              .parent
              .list(followLinks: false)
              .any(
                (entry) =>
                    fs.path.basename(entry.path) == p.posix.basename(target),
              )) {
        return true;
      }
    }
    // A v2 row may already use the normalized spelling. Two distinct
    // groups of references must never be merged to satisfy UNIQUE.
    if (!await database.containsPath(target, directory: folder)) return false;
    if (!repair) return true;
    if (!folder) return database.containsPath(source);
    final db = await database.database;
    // Mixed historical prefixes can refer to different children. Only a
    // duplicate destination row blocks a one-to-one prefix update.
    final duplicates = await db.rawQuery(
      '''
      SELECT 1 FROM subtitle_files AS old JOIN subtitle_files AS dest
        ON dest.relative_path = ? || substr(old.relative_path, length(?) + 1)
      WHERE old.relative_path >= ? AND old.relative_path < ? LIMIT 1
    ''',
      [target, source, ...SubtitleDatabase.bounds(source)],
    );
    return duplicates.isNotEmpty;
  }

  Future<void> relocate(String source, String target) async {
    if (source == target) return;
    if (target.startsWith('$source/')) {
      throw const SubtitleStoragePathException('不能移动到自身子目录');
    }
    final type = await _type(source);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.directory) {
      throw const SubtitleStoragePathException('源文件不可用');
    }
    await _begin(
      source,
      target,
      type == FileSystemEntityType.directory,
      await _rootIdentity(),
      repair: false,
    );
  }

  Future<void> _begin(
    String source,
    String target,
    bool folder,
    String id, {
    required bool repair,
  }) async {
    if (!repair && await _occupied(source, target, folder, repair: false)) {
      throw const SubtitleStoragePathException('目标已存在');
    }
    final move = _Move(
      source,
      target,
      id,
      _token(),
      repair,
      folder ? null : await _digest(source),
      'ready',
    );
    await _checkParents(move);
    if (await _type(move.temp) != _missing) {
      throw const SubtitleStoragePathException('临时路径已被占用');
    }
    // A restart must never grant a replacement directory the original's identity.
    if (folder) {
      if (await _type(source) != FileSystemEntityType.directory) {
        throw const SubtitleStoragePathException('源目录不可用');
      }
      await _publishMarker(move.proof(source), move.token);
    }
    await database.setMeta(_pending, move.encode());
    await onCheckpoint?.call('planned');
    await _resume(move);
  }

  Future<String> _digest(String path) async {
    final file = fs.file(absolute(path));
    return (await sha256.bind(file.openRead()).first).toString();
  }

  Future<void> _verify(_Move move, String path) async {
    if (move.folder) {
      if (await _type(path) == FileSystemEntityType.directory &&
          await _type(move.proof(path)) == FileSystemEntityType.file &&
          await fs.file(absolute(move.proof(path))).readAsString() ==
              move.token) {
        return;
      }
    } else if (await _type(path) == FileSystemEntityType.file &&
        await _digest(path) == move.digest) {
      return;
    }
    throw SubtitleStoragePathException('无法确认原文件或目录身份: $path');
  }

  Future<void> _rename(_Move move, String from, String to) async {
    await _verify(move, from);
    if (await _type(to) != _missing) {
      throw SubtitleStoragePathException('目标被占用，已保留原文件: $to');
    }
    if (move.folder) {
      await fs.directory(absolute(from)).rename(absolute(to));
    } else {
      await fs.file(absolute(from)).rename(absolute(to));
    }
  }

  Future<void> _checkParents(_Move move) async {
    for (final path in [move.source, move.target]) {
      absolute(path);
      var parent = p.posix.dirname(path);
      while (parent != '.') {
        if (await _type(parent) != FileSystemEntityType.directory) {
          throw const SubtitleStoragePathException('父目录不可用或是符号链接');
        }
        parent = p.posix.dirname(parent);
      }
    }
  }

  Future<void> _resume(_Move move) async {
    final db = await database.database;
    final source = move.source;
    final target = move.target;
    if (move.phase == 'ready') {
      if (await _type(move.temp) == _missing) {
        await onCheckpoint?.call('beforeStage');
        await _rename(move, source, move.temp);
        await onCheckpoint?.call('afterStage');
      } else if (await _type(source) != _missing) {
        throw const SubtitleStoragePathException('临时路径和源路径同时存在');
      }
      move.phase = 'staged';
      await database.setMeta(_pending, move.encode());
    }
    if (move.phase == 'staged') {
      if (await _type(move.temp) != _missing) {
        await _rename(move, move.temp, target);
        await onCheckpoint?.call('afterInstall');
      }
      await _verify(move, target);
      await onCheckpoint?.call('beforeDatabase');
      await db.transaction((txn) async {
        await SubtitleDatabase.moveReferences(
          txn,
          source,
          target,
          directory: move.folder,
          repair: move.repair,
        );
        if (move.folder) {
          move.phase = 'cleanup';
          await txn.update(
            'library_meta',
            {'value': move.encode()},
            where: 'key = ?',
            whereArgs: [_pending],
          );
        } else {
          await _clear(txn);
        }
        await onCheckpoint?.call('insideDatabase');
      });
      await onCheckpoint?.call('afterDatabase');
    }
    if (move.phase == 'cleanup') {
      final proof = move.proof(target);
      if (await _type(target) != FileSystemEntityType.directory) {
        throw const SubtitleStoragePathException('已移动的目录不可用');
      }
      if (await _type(proof) != _missing) {
        await _verify(move, target);
        await fs.file(absolute(proof)).delete();
      }
      await _clear(db);
    }
  }

  Future<int> _clear(DatabaseExecutor db) =>
      db.delete('library_meta', where: 'key = ?', whereArgs: [_pending]);
}

class _Move {
  _Move(
    this.source,
    this.target,
    this.root,
    this.token,
    this.repair,
    this.digest,
    this.phase,
  );
  final String source;
  final String target;
  final String root;
  final String token;
  final bool repair;
  final String? digest;
  String phase;
  bool get folder => digest == null;
  String get temp =>
      '${source.substring(0, source.lastIndexOf('/') + 1)}.kikoflu-stage-$token';
  String proof(String path) => '$path/.kikoflu-proof-$token';

  String encode() => jsonEncode({
    'source': source,
    'target': target,
    'root': root,
    'token': token,
    'repair': repair,
    'digest': digest,
    'phase': phase,
  });

  factory _Move.decode(String value) {
    final data = jsonDecode(value) as Map<String, dynamic>;
    final move = _Move(
      data['source'],
      data['target'],
      data['root'],
      data['token'],
      data['repair'],
      data['digest'],
      data['phase'],
    );
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(move.token) ||
        !{'ready', 'staged', 'cleanup'}.contains(move.phase) ||
        (move.phase == 'cleanup' && !move.folder)) {
      throw const SubtitleStoragePathException('无法识别未完成的字幕操作');
    }
    return move;
  }
}
